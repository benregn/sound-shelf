defmodule SoundShelf.Yoto.Append.ActiveJob do
  @moduledoc """
  The one shared definition of an active Yoto append job.

  Mirrors the delivery active-job predicate exactly, but for the append
  worker. A job is active when the `yoto` queue still owns it. There is
  no age limit: an old job whose state is still active blocks retry
  exactly like a fresh one.
  """

  alias SoundShelf.ObanJobActivity

  @worker "SoundShelf.Yoto.AppendWorker"
  @queue "yoto"
  @active_states [:available, :scheduled, :executing, :retryable, :suspended]
  @active_state_strings Enum.map(@active_states, &Atom.to_string/1)

  @doc "The worker name that owns append jobs."
  @spec worker() :: String.t()
  def worker, do: @worker

  @doc "The active job states as the atoms Oban uniqueness uses."
  @spec active_states() :: [atom()]
  def active_states, do: @active_states

  @doc """
  Whether the queue still owns an append job for the append ID.

  A read failure raises: a failed read is never proof that no job is
  active.
  """
  @spec active?(String.t()) :: boolean()
  def active?(append_id) when is_binary(append_id) do
    ObanJobActivity.active?(@queue, @worker, "append_id", append_id, @active_state_strings)
  end

  @doc """
  The one canonical append job changeset for the append ID.

  The job carries only the append ID, uses the serial `yoto` queue and one
  attempt: a retry can never help because a post-claim interruption must
  never re-run. Oban's uniqueness guard covers every active state forever,
  so terminal history never blocks a deliberate new request while an
  active job always does. Acceptance and the reconciliation sweep share
  this construction, so a re-enqueued job is indistinguishable from the
  original.
  """
  @spec job(String.t()) :: Ecto.Changeset.t()
  def job(append_id) when is_binary(append_id) do
    Oban.Job.new(%{"append_id" => append_id},
      worker: @worker,
      queue: @queue,
      max_attempts: 1,
      unique: [
        period: :infinity,
        states: @active_states,
        keys: [:append_id]
      ]
    )
  end
end
