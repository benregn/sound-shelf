defmodule SoundShelf.Yoto.Delivery.Actions.DeliveryControls do
  @moduledoc """
  The delivery controls projection of one audiobook's page.

  The projection is read, not stored. It carries the current delivery row,
  whether the queue still owns its job, and the advisory availability of an
  ordinary retry. It writes nothing, enqueues nothing, and performs no
  remote call: the connection check reads metadata only and never fetches,
  decrypts or refreshes a credential.

  Only the states whose presentation depends on job activity read the
  queue: `creating` and `failed`. A `delivered`, `unknown` or absent row
  never reads the queue. The job predicate is the shared one of
  `SoundShelf.Yoto.Delivery.ActiveJob`, so the page, the recovery guard
  and the transactional enqueue name the same active jobs.

  The row and its activity are read in sequence, so they can describe
  neighboring instants. Every such skew is benign and self-correcting: a
  job that settles announces itself through the lifecycle listener and the
  page reads again, while retry acceptance stays authoritative at the
  write boundary, where a stale advisory always loses.

  The advisory retry answer is `:available` or one bounded refusal:
  `active_job`, `not_connected`, `reconnect_required`, `unavailable` or a
  master eligibility code. It is computed again on every read and the
  media of an otherwise retryable failure is the only expensive check; a
  row that is not failed never probes the master. A failed read is an
  error tuple, never a "no active job" answer.
  """

  use Ash.TypedStruct

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Delivery.ActiveJob
  alias SoundShelf.Yoto.Delivery.Changes.ValidateMaster
  alias SoundShelf.Yoto.RuntimeReadiness

  typed_struct do
    field :delivery, :struct,
      constraints: [instance_of: SoundShelf.Yoto.Delivery],
      description: "The current delivery row, or nil when the audiobook has none."

    field :job_active, :boolean,
      description: """
      Whether the queue still owns the delivery's job. Read only for
      `creating` and `failed` rows; nil when no row exists or the state
      does not depend on job activity.
      """

    field :retry, :atom,
      description: """
      The advisory ordinary-retry answer: :available or one bounded refusal
      (:active_job, :not_connected, :reconnect_required, :unavailable or a
      master eligibility code). nil when the row is absent or not failed.
      """
  end

  @doc """
  Reads the delivery controls projection of one audiobook.

  An audiobook that does not exist has no controls: the row is absent.
  """
  @spec read(String.t()) :: {:ok, struct()} | {:error, Ash.Error.t()}
  def read(audiobook_id) when is_binary(audiobook_id) do
    with {:ok, delivery} <- Yoto.delivery_for_audiobook(audiobook_id) do
      {:ok, projection(audiobook_id, delivery)}
    end
  end

  defp projection(_audiobook_id, nil) do
    %__MODULE__{delivery: nil, job_active: nil, retry: nil}
  end

  defp projection(audiobook_id, %{status: status} = delivery)
       when status in [:creating, :failed] do
    job_active = ActiveJob.active?(delivery.id)

    %__MODULE__{
      delivery: delivery,
      job_active: job_active,
      retry: retry(audiobook_id, delivery, job_active)
    }
  end

  defp projection(_audiobook_id, delivery) do
    %__MODULE__{delivery: delivery, job_active: nil, retry: nil}
  end

  # The advisory answer of an ordinary retry. Only a failed row can retry
  # at all; the active queue ownership of its job always wins, and the
  # master is probed only when nothing cheaper already refuses.
  defp retry(_audiobook_id, %{status: :creating}, _job_active), do: nil

  defp retry(_audiobook_id, %{status: :failed}, true), do: :active_job

  defp retry(audiobook_id, %{status: :failed} = delivery, false) do
    case RuntimeReadiness.connection() do
      :ok -> master_retry(audiobook_id, delivery.marked_positions_ms)
      {:error, code} -> code
    end
  end

  defp master_retry(audiobook_id, positions) do
    case ValidateMaster.check_stored_selection(audiobook_id, positions, []) do
      :ok -> :available
      {:error, code} -> code
    end
  end
end
