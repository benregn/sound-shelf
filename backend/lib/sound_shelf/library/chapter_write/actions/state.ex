defmodule SoundShelf.Library.ChapterWrite.Actions.State do
  @moduledoc """
  The transient chapter-operation state read from the queue.

  An active write or restore freezes the draft. A completed write keeps it
  frozen even after the queue releases the job, because the file now carries
  the embedded chapters that make it read-only; a completed restore is
  editable again. A discarded or cancelled job freezes nothing by itself:
  the actual master must be re-probed before an edit that started earlier
  can be trusted, because a write may already have replaced the file before
  it reached that terminal state.
  """

  use Ash.TypedStruct

  import Ecto.Query

  alias SoundShelf.Repo

  @worker "SoundShelf.Library.ChapterWriteWorker"
  @queue "chapters"

  # The states the queue still owns: the operation of the book is not over.
  # A retryable or scheduled job is in flight exactly like an executing one,
  # so the draft stays frozen through the backoff.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]
  @terminal_write_states ["discarded", "cancelled"]

  typed_struct do
    field :saving, :boolean, allow_nil?: false
    field :draft_frozen, :boolean, allow_nil?: false
    field :job_id, :integer, allow_nil?: true

    field :active_operation, :atom,
      allow_nil?: true,
      constraints: [one_of: [:write, :restore]]

    field :active_phase, :atom,
      allow_nil?: true,
      constraints: [one_of: [:queued, :running, :waiting_to_retry, :paused]]

    field :terminal_operation, :atom,
      allow_nil?: true,
      constraints: [one_of: [:write, :restore]]

    field :terminal_outcome, :atom,
      allow_nil?: true,
      constraints: [one_of: [:completed, :discarded, :cancelled]]

    field :terminal_failure, :atom,
      allow_nil?: true,
      constraints: [one_of: [:write, :restore]]

    field :terminal_write_id, :integer, allow_nil?: true
    field :latest_job_id, :integer, allow_nil?: true
  end

  @doc """
  Reads the latest chapter job of one audiobook as the bounded operation state.

  Jobs written before the restore existed carry only the audiobook ID; their
  missing operation is the original chapter write. The per-book uniqueness
  rule means there is never an older active operation behind a newer settled
  one, so the latest row is the whole transient truth this state exposes.
  """
  @spec resolve(String.t()) :: struct()
  def resolve(audiobook_id) when is_binary(audiobook_id) do
    case latest_job(audiobook_id) do
      nil ->
        empty()

      %{state: state, args: args, id: job_id} ->
        operation = operation(args)
        active? = state in @active_states
        terminal_outcome = terminal_outcome(state)

        %__MODULE__{
          saving: active?,
          draft_frozen: active? or (terminal_outcome == :completed and operation == :write),
          job_id: job_id,
          active_operation: active_value(active?, operation),
          active_phase: active_value(active?, active_phase(state)),
          terminal_operation: terminal_operation(terminal_outcome, operation),
          terminal_outcome: terminal_outcome,
          terminal_failure: terminal_failure(state, operation),
          terminal_write_id: terminal_write_id(state, operation, job_id),
          latest_job_id: job_id
        }
    end
  end

  defp empty do
    %__MODULE__{
      saving: false,
      draft_frozen: false,
      job_id: nil,
      active_operation: nil,
      active_phase: nil,
      terminal_operation: nil,
      terminal_outcome: nil,
      terminal_failure: nil,
      terminal_write_id: nil,
      latest_job_id: nil
    }
  end

  defp active_value(true, value), do: value
  defp active_value(false, _value), do: nil

  defp terminal_outcome("completed"), do: :completed
  defp terminal_outcome("discarded"), do: :discarded
  defp terminal_outcome("cancelled"), do: :cancelled
  defp terminal_outcome(_state), do: nil

  defp terminal_operation(nil, _operation), do: nil
  defp terminal_operation(_outcome, operation), do: operation

  defp terminal_failure("discarded", operation), do: operation
  defp terminal_failure(_state, _operation), do: nil

  defp terminal_write_id(state, :write, job_id) when state in @terminal_write_states, do: job_id
  defp terminal_write_id(_state, _operation, _job_id), do: nil

  defp active_phase(state) when state in ["available", "scheduled"], do: :queued
  defp active_phase("executing"), do: :running
  defp active_phase("retryable"), do: :waiting_to_retry
  defp active_phase("suspended"), do: :paused
  defp active_phase(_state), do: nil

  defp latest_job(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] == ^audiobook_id,
        order_by: [desc: job.id],
        select: %{id: job.id, state: job.state, args: job.args},
        limit: 1
      )

    Repo.one(query)
  end

  defp operation(%{"operation" => "restore"}), do: :restore
  defp operation(_args), do: :write
end
