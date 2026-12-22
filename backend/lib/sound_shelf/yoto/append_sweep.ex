defmodule SoundShelf.Yoto.AppendSweep do
  @moduledoc """
  Reconciles append rows whose jobs are observably gone.

  Two stranded classes exist, and both are reconciled in the safe
  direction:

  - A `pending` row with no active job never reached any write: the job
    died before the claim. Re-enqueueing it is idempotent by design —
    nothing it re-runs can have written.
  - An `appending` row whose executor is gone can never settle itself:
    the single-attempt job is over, and the write outcome is uncertain.
    It is persisted `unconfirmed` — never retried, never re-POSTed — and
    the target hold is retained for operator resolution.

  The executor is gone when the queue no longer owns the job, or when the
  claim-or-evidence timestamp is older than the conservative worker
  deadline margin: no live worker survives its timeout, however the job
  row looks on a node that died before Oban could record the end. The
  sweep never touches a young row whose job the queue still owns.
  """

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Append
  alias SoundShelf.Yoto.Append.ActiveJob

  require Ash.Query
  require Logger

  # The worker deadline plus a margin for the final transactions: a claim
  # older than this cannot have a live executor. The worker timeout is
  # 45 minutes; the sweep margin is one hour.
  @stale_claim_seconds 3_600

  @doc """
  Reconciles every stranded append row once.

  Returns the counts of what the sweep did, for the worker's own
  observability. Individual settlement failures are logged and skipped:
  the next sweep retries them.
  """
  @spec sweep(DateTime.t()) :: %{reenqueued: non_neg_integer(), unconfirmed: non_neg_integer()}
  def sweep(now \\ DateTime.utc_now()) do
    %{
      reenqueued: reenqueue_jobless_pending(),
      unconfirmed: unconfirm_stale_appending(now)
    }
  end

  defp reenqueue_jobless_pending do
    Append
    |> Ash.Query.filter(status == :pending)
    |> Ash.read!()
    |> Enum.count(&reenqueue/1)
  end

  defp reenqueue(append) do
    if ActiveJob.active?(append.id) do
      false
    else
      case append.id |> ActiveJob.job() |> Oban.insert() do
        {:ok, _job} ->
          Logger.info("event=yoto_append_sweep_reenqueued id=#{append.id}")
          true

        {:error, _changeset} ->
          false
      end
    end
  end

  defp unconfirm_stale_appending(now) do
    Append
    |> Ash.Query.filter(status == :appending)
    |> Ash.read!()
    |> Enum.count(&unconfirm_if_stale(&1, now))
  end

  defp unconfirm_if_stale(append, now) do
    if stale_executor?(append, now) do
      case Yoto.mark_append_unconfirmed(append) do
        {:ok, _unconfirmed} ->
          Logger.info("event=yoto_append_sweep_unconfirmed id=#{append.id}")
          true

        {:error, _not_committed} ->
          false
      end
    else
      false
    end
  end

  defp stale_executor?(append, now) do
    not ActiveJob.active?(append.id) or claim_expired?(append, now)
  end

  # A claim older than the deadline cannot have a live executor: the worker
  # timeout kills every execution well before this, whether or not Oban
  # recorded the end. updated_at is the claim time or the later evidence
  # commit; both precede the write, and the one-hour margin still expires
  # only after the 45-minute worker deadline.
  defp claim_expired?(append, now) do
    DateTime.diff(now, append.updated_at, :second) > @stale_claim_seconds
  end
end
