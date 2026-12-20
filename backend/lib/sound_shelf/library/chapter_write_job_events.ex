defmodule SoundShelf.Library.ChapterWriteJobEvents do
  @moduledoc """
  Announces the settlement of a chapter-file job.

  The worker announces every attempt before it returns, but the queue still
  owns the job at that moment. A page that reads immediately can therefore
  see the old active state and keep its saving or restoring presentation
  after the queue settles the job. Oban records the terminal state first and
  emits its job events afterwards, so this listener is the post-settlement
  invalidation: when it runs, a fresh read already sees that the queue no
  longer owns the job.

  Only the chapter-write worker of the `chapters` queue is handled. A
  completed, cancelled or discarded job announces the audiobook ID the job
  carries. A retryable failure is not a settlement. Oban's Lifeline does not
  emit a job event when it discards an orphaned executing job, so the
  plugin's own stop event is read as the same settlement signal; rescued
  jobs remain active and are not settlements. Every other worker, queue,
  state and malformed job shape is ignored by the shared settlement
  projection.

  The listener never repairs, replays or mutates anything. Resolving the
  audiobook IDs of Lifeline jobs is its only database access. That fallible
  lookup and every publication run behind bounded non-raising boundaries:
  an infrastructure failure is logged without the raw diagnostic and can
  never raise through telemetry and detach the handler. If an announcement
  is lost, the persisted queue and file state stay authoritative and a
  reopened page rebuilds from them.
  """

  use SoundShelf.ObanJobSettlement,
    handler_id: "sound-shelf-chapter-write-job-events",
    events: [[:oban, :job, :stop], [:oban, :job, :exception], [:oban, :plugin, :stop]],
    worker: "SoundShelf.Library.ChapterWriteWorker",
    queue: "chapters",
    args_key: "audiobook_id"

  alias SoundShelf.Isolated
  alias SoundShelf.Library
  alias SoundShelf.ObanJobActivity
  alias SoundShelf.ObanJobSettlement
  alias SoundShelf.PubSubBroadcast

  require Logger

  # Lifeline metadata names jobs, not audiobooks. One query resolves the
  # audiobook IDs of the settled chapter-worker jobs; malformed or foreign
  # IDs are ignored exactly like malformed job events. The lookup runs in
  # isolation because a database exception must never raise through the
  # telemetry callback. A failed lookup announces nothing, logs the bounded
  # refusal, and leaves the persisted state exactly as it is.
  defp announce_jobs([]), do: :ok

  defp announce_jobs(job_ids) do
    case lookup_audiobook_ids(job_ids) do
      {:ok, audiobook_ids} ->
        Enum.each(audiobook_ids, &announce_audiobook_id/1)

      {:error, _reason} ->
        lookup_refused(job_ids)
    end
  end

  defp lookup_audiobook_ids(job_ids) do
    lookup = lookup_fun()
    Isolated.call(fn -> lookup.(job_ids) end)
  end

  defp announce_audiobook_id(audiobook_id) do
    case ObanJobSettlement.canonical_uuid_v7(audiobook_id) do
      {:ok, canonical} -> announce(canonical)
      :error -> :ok
    end
  end

  # Test seam only: the locked lookup is injected through the process
  # dictionary, the same pattern as the Req test seams. Production always
  # uses ObanJobActivity.args_values/4.
  defp lookup_fun do
    case Process.get({__MODULE__, :lookup_audiobook_ids}) do
      fun when is_function(fun, 1) -> fun
      _none -> &ObanJobActivity.args_values(&1, @queue, @worker, @args_key)
    end
  end

  # The announcement is the same ID-only invalidation the worker publishes.
  # The topic action cannot fail for an identity already canonicalized by the
  # projector; the broadcast boundary carries the only fallible part.
  defp announce(audiobook_id) do
    case notify_fun().(audiobook_id) do
      :ok ->
        :ok

      {:error, reason} ->
        announcement_refused(audiobook_id, reason)
    end
  end

  defp notify_fun do
    case Process.get({__MODULE__, :notify_chapters_changed}) do
      fun when is_function(fun, 1) -> fun
      _none -> &broadcast_chapters_changed/1
    end
  end

  defp broadcast_chapters_changed(audiobook_id) do
    PubSubBroadcast.broadcast(
      SoundShelf.PubSub,
      Library.audiobook_topic!(audiobook_id),
      {:chapters_changed, audiobook_id}
    )
  end

  # The refusal is bounded: the event and the canonical audiobook ID. No raw
  # error, path or exception ever reaches the log.
  defp announcement_refused(audiobook_id, reason) do
    bounded_reason = if is_atom(reason), do: reason, else: :publication_failed

    Logger.warning(
      "chapter_settlement_announcement_refused event=chapter_settlement_announcement_refused id=#{audiobook_id} reason=#{bounded_reason}"
    )

    :ok
  end

  defp lookup_refused(job_ids) do
    count = length(List.wrap(job_ids))

    Logger.warning("chapter_settlement_lookup_failed event=chapter_settlement_lookup_failed count=#{count}")

    :ok
  end
end
