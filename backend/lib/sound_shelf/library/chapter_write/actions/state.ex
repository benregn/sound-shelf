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

    field :active_operation, :atom,
      allow_nil?: true,
      constraints: [one_of: [:write, :restore]]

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

        %__MODULE__{
          saving: active?,
          draft_frozen: active? or (state == "completed" and operation == :write),
          active_operation: if(active?, do: operation),
          terminal_failure: if(state == "discarded", do: operation),
          terminal_write_id: terminal_write_id(state, operation, job_id),
          latest_job_id: job_id
        }
    end
  end

  defp empty do
    %__MODULE__{
      saving: false,
      draft_frozen: false,
      active_operation: nil,
      terminal_failure: nil,
      terminal_write_id: nil,
      latest_job_id: nil
    }
  end

  defp terminal_write_id(state, :write, job_id) when state in @terminal_write_states, do: job_id
  defp terminal_write_id(_state, _operation, _job_id), do: nil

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
