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
  alias SoundShelf.Library.Audiobook.Changes.RecordImportStage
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

  # The fixed stages an import worker may have observed. They are evidence
  # for presentation only, never recovery checkpoints. The write side owns
  # the list, so a stored stage is always one this read accepts.
  @stages RecordImportStage.stages()

  @canonical_time_regex ~r/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[.][0-9]{6}Z$/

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

  # The live position of the one executing attempt, keyed by its exact
  # identity: job, attempt and attempt time. Anything else — a record
  # whose state is not processing, a job the queue does not own or does
  # not execute, a pruned history — has no position. The projection is the
  # allowlisted pass and positive microsecond position only: never a
  # process identity, a job reference, a timestamp or a raw string.
  defp ffmpeg_progress(record, %Oban.Job{state: "executing"} = job) do
    if record.state == :processing do
      SoundShelf.Library.ImportProgress.read({record.id, job.id, job.attempt, job.attempted_at})
    else
      nil
    end
  end

  defp ffmpeg_progress(_record, _job), do: nil

  @doc false
  @spec progress(String.t()) :: {:ok, map()} | {:error, Ash.Error.t()}
  def progress(audiobook_id) when is_binary(audiobook_id) do
    with {:ok, record} <- Ash.get(Audiobook, audiobook_id) do
      active_job = if record.state == :processing, do: active_job(record.id)
      {:ok, progress_for(record, active_job)}
    end
  end

  @doc false
  @spec for_records([Ash.Resource.Record.t()]) :: [struct()]
  def for_records(records) when is_list(records) do
    processing_ids =
      records
      |> Enum.filter(&(&1.state == :processing))
      |> Enum.map(& &1.id)

    jobs_by_audiobook = active_jobs(processing_ids)

    Enum.map(records, fn record ->
      status_for(record, Map.get(jobs_by_audiobook, record.id))
    end)
  end

  def for_records(_records), do: raise(ArgumentError, "execution status records must be a list")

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

      %Oban.Job{state: "executing"} = job ->
        # Only an executing job proves that the import runs. The nested
        # legacy activity is the last milestone observed by exactly this
        # attempt; untied legacy activity is never evidence.
        status(:running, record, observation_activity(record, job))

      %Oban.Job{state: "available"} ->
        status(:queued, record)

      %Oban.Job{state: job_state} when job_state in ["retryable", "scheduled"] ->
        status(:retry_wait, record)

      %Oban.Job{} ->
        # A suspended job waits for a person, not for a worker.
        status(:not_running, record)
    end
  end

  # The detailed private projection. It shares the record and newest-active
  # job read of the compact projection, but returns only safe presentation
  # facts: never the stored snapshot, the job row or the attempt identity.
  defp progress_for(record, active_job) do
    summary = status_for(record, active_job)

    progress = %{
      status: summary.status,
      last_error: summary.last_error,
      stage: nil,
      timestamp: nil,
      context: nil,
      ffmpeg: ffmpeg_progress(record, active_job)
    }

    case summary.status do
      :ready ->
        %{progress | context: :finished, timestamp: datetime_text(record.import_finished_at)}

      :failed ->
        %{progress | context: :failed, timestamp: datetime_text(record.import_finished_at)}

      :queued ->
        queued_progress(progress, active_job)

      :running ->
        running_progress(progress, record, active_job)

      :retry_wait ->
        retry_progress(progress, record, active_job)

      :not_running ->
        history_progress(progress, record)

      _unknown ->
        progress
    end
  end

  defp queued_progress(progress, %Oban.Job{attempt: 0, inserted_at: inserted_at}) do
    %{progress | context: :queued, timestamp: datetime_text(inserted_at)}
  end

  defp queued_progress(progress, _job), do: progress

  defp running_progress(progress, record, %Oban.Job{} = job) do
    case matching_observation(record, job) do
      nil ->
        %{progress | context: :started, timestamp: datetime_text(job.attempted_at)}

      observation ->
        %{
          progress
          | stage: observation.stage,
            timestamp: observation.reached_at,
            context: :last_recorded
        }
    end
  end

  defp running_progress(progress, _record, _job), do: progress

  defp retry_progress(progress, record, %Oban.Job{} = job) do
    case matching_observation(record, job) do
      nil ->
        progress

      observation ->
        %{
          progress
          | stage: observation.stage,
            timestamp: observation.reached_at,
            context: :before_retry
        }
    end
  end

  defp retry_progress(progress, _record, _job), do: progress

  # With no running or queued job the observation is explicitly history of
  # this book. It is not attributed to a current job, so no identity match is
  # required here; this is the only unscoped use.
  defp history_progress(progress, record) do
    case valid_observation(record.import_stage) do
      nil ->
        progress

      observation ->
        %{
          progress
          | stage: observation.stage,
            timestamp: observation.reached_at,
            context: :no_work_history
        }
    end
  end

  # The nested public API keeps its old field and values. For an executing
  # job it now means the last milestone observed by exactly that attempt.
  defp observation_activity(record, job) do
    case matching_observation(record, job) do
      %{stage: :acquiring} ->
        :acquiring

      %{stage: stage} when stage in [:preparing, :encoding, :publishing] ->
        :preparing

      %{stage: stage}
      when stage in [:checking_candidate, :checking_published, :checking_existing] ->
        :verifying

      _no_matching_observation ->
        nil
    end
  end

  defp matching_observation(record, %Oban.Job{} = job) do
    with %{attempted_at: attempted_at} = observation <- valid_observation(record.import_stage),
         job_time when is_binary(job_time) <- datetime_text(job.attempted_at),
         true <- observation.job_id == job.id,
         true <- observation.attempt == job.attempt,
         true <- attempted_at == job_time do
      observation
    else
      _no_exact_match -> nil
    end
  end

  # Only the fixed JSON shape is evidence. A malformed or old snapshot is
  # absent rather than a repair task or a diagnostic leak.
  defp valid_observation(snapshot) when is_map(snapshot) do
    with %{
           "stage" => stage_text,
           "job_id" => job_id,
           "attempt" => attempt,
           "attempted_at" => attempted_at,
           "reached_at" => reached_at
         } <- snapshot,
         true <- is_integer(job_id) and job_id > 0,
         true <- is_integer(attempt) and attempt > 0,
         true <- canonical_time?(attempted_at),
         true <- canonical_time?(reached_at),
         {:ok, stage} <- stage_atom(stage_text) do
      %{
        stage: stage,
        job_id: job_id,
        attempt: attempt,
        attempted_at: attempted_at,
        reached_at: reached_at
      }
    else
      _invalid -> nil
    end
  end

  defp valid_observation(_snapshot), do: nil

  defp stage_atom(stage_text) when is_binary(stage_text) do
    case Enum.find(@stages, &(Atom.to_string(&1) == stage_text)) do
      nil -> :error
      stage -> {:ok, stage}
    end
  end

  defp stage_atom(_stage), do: :error

  defp canonical_time?(time) when is_binary(time) do
    String.match?(time, @canonical_time_regex) and
      match?({:ok, _time, 0}, DateTime.from_iso8601(time))
  end

  defp canonical_time?(_time), do: false

  defp datetime_text(%DateTime{microsecond: {_microsecond, 6}, utc_offset: 0, std_offset: 0} = time) do
    DateTime.to_iso8601(time)
  end

  defp datetime_text(_time), do: nil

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

  # The active jobs of the supplied records, read with one bounded query;
  # newest active job wins for each book.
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
