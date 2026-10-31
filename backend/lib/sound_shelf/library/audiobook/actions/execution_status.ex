defmodule SoundShelf.Library.Audiobook.Actions.ExecutionStatus do
  @moduledoc """
  The transient execution status of one audiobook's import.

  The status is stored nowhere. It is read from the audiobook's own
  lifecycle state and from the import job the queue currently owns, so it
  describes the work that is really happening and not a remembered
  intention.

  A terminal audiobook wins: a ready or a failed audiobook reports its own
  state, whatever the queue still holds for it. A processing audiobook
  reports the job the queue owns: an available job is queued, an executing
  job is running and carries the activity the worker recorded, a retryable
  or a scheduled job waits for its next attempt, and a suspended job or an
  audiobook without an active job is not running and needs a person.

  The activity never proves that an import runs. Only an executing job
  does. The activity of an attempt that is over is never reported as
  current work.

  The status carries no job argument, no job error and no path. Its only
  error is one of the fixed, allowlisted messages of the import path: a
  stored error that is not one of them becomes the fixed internal error
  message.
  """

  use Ash.TypedStruct

  import Ecto.Query

  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.ImportJobEvents
  alias SoundShelf.Repo

  typed_struct do
    field :status, :atom,
      allow_nil?: false,
      constraints: [one_of: [:ready, :failed, :queued, :running, :retry_wait, :not_running]]

    field :activity, :atom, constraints: [one_of: [:acquiring, :preparing, :verifying]]

    field :last_error, :string
  end

  # The import worker of the import queue.
  @worker "SoundShelf.Library.ImportWorker"
  @queue "imports"

  # The states the queue still owns: the job of the audiobook is not over.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  @doc """
  Reads the execution status of one audiobook.

  An audiobook that does not exist has no status.
  """
  @spec read(String.t()) :: {:ok, struct()} | {:error, Ash.Error.t()}
  def read(audiobook_id) when is_binary(audiobook_id) do
    with {:ok, record} <- Ash.get(Audiobook, audiobook_id) do
      active_job = if record.state == :processing, do: active_job(record.id)
      {:ok, status_for(record, active_job)}
    end
  end

  @doc false
  @spec for_page([Ash.Resource.Record.t()]) :: [struct()]
  def for_page(records) when is_list(records) do
    if Enum.count_until(records, 51) <= 50 do
      processing_ids =
        records
        |> Enum.filter(&(&1.state == :processing))
        |> Enum.map(& &1.id)

      jobs_by_audiobook = active_jobs(processing_ids)

      Enum.map(records, fn record ->
        status_for(record, Map.get(jobs_by_audiobook, record.id))
      end)
    else
      raise ArgumentError, "library status page cannot exceed 50 records"
    end
  end

  def for_page(_records), do: raise(ArgumentError, "library status page must be a list")

  # The status of a known audiobook. A terminal audiobook reports its own
  # state, a processing one reports the job the queue owns.
  defp status_for(record, active_job) do
    case record.state do
      :ready -> status(:ready, record)
      :failed -> status(:failed, record)
      :processing -> processing(record, active_job)
      _unknown -> status(:not_running, record)
    end
  end

  defp processing(record, active_job) do
    case active_job do
      nil ->
        status(:not_running, record)

      %Oban.Job{state: "executing"} ->
        # Only an executing job proves that the import runs. Its activity
        # says what the worker is doing right now.
        status(:running, record, record.activity)

      %Oban.Job{state: "available"} ->
        status(:queued, record)

      %Oban.Job{state: job_state} when job_state in ["retryable", "scheduled"] ->
        status(:retry_wait, record)

      %Oban.Job{} ->
        # A suspended job waits for a person, not for a worker.
        status(:not_running, record)
    end
  end

  # The job the queue still owns for one audiobook. The newest active job
  # wins over the history of finished ones, and a pruned history simply
  # leaves the audiobook without an active job.
  defp active_job(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] == ^audiobook_id,
        where: job.state in ^@active_states,
        order_by: [desc: job.id],
        limit: 1
      )

    Repo.one(query)
  end

  # A Cinder page already contains at most 50 visible records. Read all their
  # active jobs with one bounded query; newest active job wins for each book.
  defp active_jobs([]), do: %{}

  defp active_jobs(audiobook_ids) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] in ^audiobook_ids,
        where: job.state in ^@active_states,
        distinct: fragment("?->>'audiobook_id'", job.args),
        order_by: [asc: fragment("?->>'audiobook_id'", job.args), desc: job.id]
      )

    query
    |> Repo.all()
    |> Enum.reduce(%{}, fn job, jobs_by_audiobook ->
      Map.put_new(jobs_by_audiobook, job.args["audiobook_id"], job)
    end)
  end

  defp status(status, record), do: status(status, record, nil)

  defp status(status, record, activity) do
    %__MODULE__{
      status: status,
      activity: activity,
      last_error: ImportJobEvents.safe_message(record.last_error)
    }
  end
end
