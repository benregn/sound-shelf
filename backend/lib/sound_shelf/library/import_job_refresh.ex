defmodule SoundShelf.Library.ImportJobRefresh do
  @moduledoc """
  Relays committed import job changes to the library's refresh topics.

  The Oban engine reports every import job transition through its
  documented `[:oban, :engine]` spans, but a span resolves inside the
  caller's transaction: a staged job, a rescued job or a job inside an
  `Ecto.Multi` is only committed later, and a rolled-back change announces
  nothing. So this relay does not announce at the span itself. It
  identifies the affected import jobs in the emitting process and hands a
  minimal list of audiobook ids to the configured Oban notifier. The
  notifier's `pg_notify` runs on the caller's connection, so PostgreSQL
  delivers it only when the surrounding transaction commits.

  The listener is a small supervised process. It registers on its own
  notifier channel, receives the committed ids as
  `{:notification, :import_refresh, %{"audiobook_ids" => ids}}` and asks
  `SoundShelf.Library.Notifications` to broadcast `%{audiobook_id: id}` on
  the topic of the audiobook and on the topic of the library. The payload
  is a hint and never a truth: a reader re-reads the backend.

  Only the configured Oban instance, the import worker and the `imports`
  queue are handled. A span that names full jobs is filtered on worker,
  queue and the `audiobook_id` argument directly. The engine's bulk
  transitions and the public by-id operations carry only job ids, so
  those are resolved with a targeted lookup of exactly the affected rows.

  A deleted job cannot be looked up afterwards, so the two deletion spans
  take a small job id to audiobook id snapshot at span start, keyed by the
  span's `telemetry_span_context`, and the stop or the exception consumes
  and drops it. A bulk delete intersects the snapshot with the ids the
  engine actually deleted. A matching job inserted between the snapshot
  and the delete can be deleted without an announcement; that is the
  accepted best-effort limit of the administrative operation.

  The spans do not change the job. Queue pauses and resumes are queue
  signals, not job transitions, and there is no projection to keep. The
  notifications themselves are refresh hints: no delivery is guaranteed,
  nothing is persisted and a missed hint is only ever followed by the next
  change or by a reopen of the page.
  """

  use GenServer

  import Ecto.Query

  alias Oban.Job
  alias SoundShelf.Library.Notifications

  require Logger

  @handler_id "sound-shelf-import-job-refresh"
  @instance Oban
  @channel :import_refresh
  @worker "SoundShelf.Library.ImportWorker"
  @queue "imports"

  # Spans that report their affected jobs under `job` or `jobs` in their
  # stop metadata. Insertion, the queue's fetch and stage, the executor's
  # ack outcomes, the lifeline's rescue and the administrative bulk
  # transitions all follow these two shapes.
  @job_spans ~w(insert_job complete_job error_job snooze_job cancel_job discard_job)a
  @jobs_spans ~w(insert_all_jobs fetch_jobs stage_jobs rescue_jobs cancel_all_jobs retry_all_jobs)a

  # Retry and delete report the job the caller gave, which may be a bare
  # `%Oban.Job{id: id}` without arguments. The two deletions additionally
  # watch the start of their span, because the row is gone at the stop.
  @deletion_spans ~w(delete_job delete_all_jobs)a

  @doc """
  Attaches the handler that turns import job spans into refresh
  notifications.

  It is attached before the queue starts, so the first transition of the
  first job already announces. Attaching it twice is not an error.
  """
  @spec attach() :: :ok
  def attach do
    stops =
      for event <- @job_spans ++ @jobs_spans ++ [:retry_job],
          do: [:oban, :engine, event, :stop]

    deletions =
      for event <- @deletion_spans,
          suffix <- [:start, :stop, :exception],
          do: [:oban, :engine, event, suffix]

    case :telemetry.attach_many(
           @handler_id,
           stops ++ deletions,
           &__MODULE__.handle_event/4,
           nil
         ) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(_opts) do
    :ok = Oban.Notifier.listen(@instance, @channel)
    {:ok, nil}
  end

  @impl GenServer
  def handle_info({:notification, @channel, %{"audiobook_ids" => ids}}, state)
      when is_list(ids) do
    Enum.each(ids, &Notifications.broadcast_refresh/1)

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc false
  def handle_event([:oban, :engine, event, :stop], _measurements, metadata, _config) do
    if own_instance?(metadata) do
      case audiobook_ids(event, metadata) do
        [] -> :ok
        audiobook_ids -> notify(metadata.conf, audiobook_ids)
      end
    end

    :ok
  rescue
    _exception -> failed(event)
  end

  def handle_event([:oban, :engine, event, :start], _measurements, metadata, _config) do
    if own_instance?(metadata) do
      metadata
      |> snapshot_key()
      |> Process.put(snapshot(event, metadata))
    end

    :ok
  rescue
    _exception -> failed(event)
  end

  def handle_event([:oban, :engine, _event, :exception], _measurements, metadata, _config) do
    metadata |> snapshot_key() |> Process.delete()
    :ok
  end

  # A full job record names its audiobook in its arguments. Only the
  # import worker of the imports queue is ever announced.
  defp audiobook_ids(event, %{job: job}) when event in @job_spans do
    ids_of_jobs([job])
  end

  defp audiobook_ids(event, %{conf: conf, jobs: jobs}) when event in @jobs_spans do
    {direct, pending} =
      Enum.reduce(jobs, {[], []}, fn
        %{worker: @worker, queue: @queue, args: %{"audiobook_id" => id}}, {direct, pending} ->
          {[id | direct], pending}

        # The engine's bulk transitions return the job's id, queue and
        # state only; the id resolves its audiobook with a lookup.
        %{id: job_id, queue: @queue}, {direct, pending} ->
          {direct, [job_id | pending]}

        _other, acc ->
          acc
      end)

    direct ++ ids_by_job_ids(conf, pending)
  end

  defp audiobook_ids(:retry_job, %{job: %{args: args} = job}) when is_map(args) do
    ids_of_jobs([job])
  end

  defp audiobook_ids(:retry_job, %{conf: conf, job: %{id: job_id}}) do
    ids_by_job_ids(conf, [job_id])
  end

  # The row is already gone, so the span-start snapshot says which job id
  # belonged to which audiobook. A bulk delete announces only the ids it
  # actually deleted.
  defp audiobook_ids(:delete_all_jobs, %{jobs: jobs} = metadata) when is_list(jobs) do
    snapshot = take_snapshot(metadata)

    for %{id: job_id} <- jobs, audiobook_id = snapshot[job_id], do: audiobook_id
  end

  defp audiobook_ids(:delete_job, %{job: %{args: args} = job} = metadata) when is_map(args) do
    take_snapshot(metadata)
    ids_of_jobs([job])
  end

  defp audiobook_ids(:delete_job, %{job: %{id: job_id}} = metadata) do
    case take_snapshot(metadata)[job_id] do
      nil -> []
      audiobook_id -> [audiobook_id]
    end
  end

  defp audiobook_ids(_event, _metadata), do: []

  # The audiobooks of the jobs whose ids were handed over. The same worker
  # and queue boundary applies, so a foreign job that borrowed the imports
  # queue never announces.
  defp ids_by_job_ids(_conf, []), do: []

  defp ids_by_job_ids(conf, job_ids) do
    query =
      from(job in Job,
        where:
          job.id in ^job_ids and job.worker == ^@worker and job.queue == ^@queue and
            not is_nil(job.args["audiobook_id"]),
        select: job.args["audiobook_id"]
      )

    query
    |> conf.repo.all()
    |> Enum.uniq()
  end

  defp ids_of_jobs(jobs) do
    for %{worker: @worker, queue: @queue, args: %{"audiobook_id" => id}} <- jobs, do: id
  end

  # The snapshot of a deletion span: which job ids that the operation is
  # about to delete belong to which audiobook. A single job given with
  # full arguments needs none.
  defp snapshot(:delete_job, %{job: %{args: args}}) when is_map(args), do: %{}

  defp snapshot(:delete_job, %{conf: conf, job: %{id: job_id}}) do
    case ids_by_job_ids(conf, [job_id]) do
      [audiobook_id | _rest] -> %{job_id => audiobook_id}
      [] -> %{}
    end
  end

  defp snapshot(:delete_all_jobs, %{conf: conf, queryable: queryable}) do
    queryable
    |> exclude(:select)
    |> where([job], job.worker == ^@worker and job.queue == ^@queue)
    |> select([job], {job.id, job.args["audiobook_id"]})
    |> conf.repo.all()
    |> Map.new()
  end

  defp snapshot_key(metadata), do: {__MODULE__, metadata.telemetry_span_context}

  # Reads and drops the snapshot of the span that is resolving.
  defp take_snapshot(metadata) do
    key = snapshot_key(metadata)
    Process.delete(key) || %{}
  end

  # Only the configured instance announces. An engine operation carried
  # out under another instance's name never touches these topics.
  defp own_instance?(%{conf: %{name: @instance}}), do: true
  defp own_instance?(_metadata), do: false

  # The committed ids go to the notifier of the instance that produced
  # them, on this relay's own channel. PostgreSQL holds the message until
  # the caller's transaction commits and drops it on a rollback.
  defp notify(conf, audiobook_ids) do
    case Oban.Notifier.notify(conf.name, @channel, %{audiobook_ids: Enum.uniq(audiobook_ids)}) do
      :ok -> :ok
      {:error, _error} -> failed(:notify)
    end
  end

  # A failure of the relay itself is bounded and never raised into the
  # process that ran the job: the fixed event and nothing else. A missed
  # hint is only a missed refresh, and the next change or a reopen reads
  # the backend again.
  defp failed(event) do
    Logger.warning("import_job_refresh_failed event=import_job_refresh_failed span=#{event}")
  end
end
