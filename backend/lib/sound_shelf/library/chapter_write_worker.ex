defmodule SoundShelf.Library.ChapterWriteWorker do
  @moduledoc """
  Runs the mutually exclusive chapter-file operation of one audiobook.

  The worker is a plain Oban worker on the `chapters` queue. A chapter-write
  job carries only the audiobook ID — including every job written before the
  restore existed — while a restore job carries the same ID and the validated
  `"restore"` operation. Both shapes are unique on the audiobook ID alone, so
  a save and a restore can never interleave. The storage root and every
  technical setting come from the server's own configuration, never from the
  job.

  Every write attempt answers the same question from the file itself before
  it writes anything: what are the master's chapters against the pending
  write. The pending write is derived from the book's current draft marks,
  which are frozen for as long as the queue owns the job, so they are the
  write the listener confirmed.

  - A master without chapters is owed the write: the worker remuxes the
    audio stream copy with the chapter metadata through the media
    preparation and replaces the master atomically, keeping the original
    as the book's backup.
  - A master whose chapters already are the pending write is finished:
    an earlier attempt was interrupted after the replacement, and there
    is nothing left to do. The retry never rewrites.
  - A master carrying any other chapters is refused forever: rewriting
    would silently replace chapters the write never produced, so the job
    is discarded instead of retried.

  A restore attempt also probes the file itself. A chaptered master is
  replaced by its verified pre-chapters backup. A chapterless master on a
  first attempt means no restore was owed and is refused; on a later attempt
  it means an earlier attempt was interrupted after the atomic replacement,
  so the job finishes without renaming anything again.

  A failure before either replacement — a failed probe, remux, verification
  or sync — is an ordinary error and the job retries. A failure after the
  replacement is indistinguishable from success at the queue, so the next
  attempt's probe finishes the job without rewriting or restoring again.

  The operation is announced on the audiobook's own topic after every
  attempt, so a listening page rereads the book instead of trusting the
  outcome it is told. That early announcement is only a hint while the queue
  still owns the job; `ChapterWriteJobEvents` announces once more after Oban
  records a terminal state. Both announcements are best-effort: the
  operation is already decided when they run, and their failure never
  changes the job's answer.
  """

  # An active job is one the queue still owns: available, scheduled,
  # executing, retryable or suspended. The period is infinite, so an active
  # job blocks the book's other chapter operation for as long as it is active.
  use Oban.Worker,
    queue: :chapters,
    max_attempts: 3,
    unique: [
      fields: [:args, :queue, :worker],
      keys: [:audiobook_id],
      period: :infinity,
      states: :incomplete
    ]

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Media
  alias SoundShelf.PubSubBroadcast
  alias SoundShelf.Storage

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: perform(job, [])

  @doc """
  Runs the job with trusted per-call options.

  A write job carries nothing but the audiobook ID; a restore job adds only
  the validated `"restore"` operation. The options are application code for
  this call, never job arguments: the `:root` is the storage root and the
  rest are the media preparation's own technical options.
  """
  def perform(%Oban.Job{args: %{"audiobook_id" => audiobook_id} = args}, opts)
      when is_binary(audiobook_id) and map_size(args) == 1 do
    write_audiobook(audiobook_id, opts)
  end

  def perform(
        %Oban.Job{args: %{"audiobook_id" => audiobook_id, "operation" => "restore"} = args} = job,
        opts
      )
      when is_binary(audiobook_id) and map_size(args) == 2 do
    restore_audiobook(audiobook_id, Map.get(job, :attempt) || 1, opts)
  end

  def perform(%Oban.Job{}, _opts), do: {:error, :invalid_arguments}

  @doc """
  Writes the draft chapters of one audiobook with trusted per-call options.

  The options are application code for this call, never job arguments. The
  `:root` is the storage root; the rest reaches the media preparation.
  """
  @spec write_audiobook(String.t(), keyword()) :: :ok | {:error, atom()} | {:discard, atom()}
  def write_audiobook(audiobook_id, opts \\ []) do
    result = write(audiobook_id, opts)
    announce(audiobook_id)
    result
  end

  defp write(audiobook_id, opts) do
    with {:ok, record} <- audiobook(audiobook_id),
         {:ok, reference} <- master_reference(record),
         {:ok, media} <- probe(record, reference, opts),
         {:ok, chapters} <- pending_chapters(record, media) do
      write_decision(record, reference, chapters, opts)
    end
  end

  # A restore attempt is announced exactly like a write attempt. The page
  # still reads the file and the queue again; the announcement is only the
  # hint that they may have changed.
  defp restore_audiobook(audiobook_id, attempt, opts) do
    result = restore(audiobook_id, attempt, opts)
    announce(audiobook_id)
    result
  end

  defp restore(audiobook_id, attempt, opts) do
    with {:ok, record} <- audiobook(audiobook_id),
         {:ok, reference} <- master_reference(record),
         {:ok, media} <- probe(record, reference, opts) do
      restore_decision(record, reference, media, attempt, opts)
    end
  end

  # The file itself decides the retry shape. A chapterless master on a first
  # attempt means the restore was started for a book that did not need it,
  # so it is refused. On a later attempt the same file means an earlier
  # attempt was interrupted after the atomic replacement: the restore is
  # already finished and must not be performed again. Only a chaptered
  # master is restored.
  defp restore_decision(record, reference, media, attempt, opts) do
    case Map.get(media, :chapters) do
      chapters when chapters in [[], nil] ->
        if attempt > 1 do
          :ok
        else
          {:discard, :not_saved}
        end

      _chaptered ->
        restore_master(record, reference, opts)
    end
  end

  defp restore_master(record, reference, opts) do
    case Media.restore_original_master(reference, media_options(opts)) do
      {:ok, _restored} ->
        :ok

      {:error, :backup_missing} ->
        {:discard, :no_backup}

      {:error, reason} ->
        warning("restore_failed", record.id, reason)
        {:error, reason}
    end
  end

  # The audiobook must exist and be ready: the save action validated both,
  # and a book that is neither can never become writable by retrying, so the
  # job is discarded instead of spending attempts on it.
  defp audiobook(audiobook_id) do
    case Library.get_audiobook(audiobook_id) do
      {:ok, %{state: :ready} = record} -> {:ok, record}
      {:ok, _not_ready} -> {:discard, :not_ready}
      {:error, _error} -> {:discard, :unknown_audiobook}
    end
  end

  # The owned master reference of the record, built the way the import
  # builds it: the record's own directory and master path, never a path of
  # the job.
  defp master_reference(%{master_path: master_path} = record) when is_binary(master_path) do
    {:ok,
     %Storage.Master{
       audiobook_id: record.id,
       storage_directory: record.storage_directory,
       master_path: master_path
     }}
  end

  defp master_reference(_record), do: {:discard, :master_unavailable}

  # The codec decides the first chapter start, so the probe runs before the
  # pending write is derived. An unreadable master is a retriable error: the
  # file is resolved and probed again on the next attempt, and the draft
  # stays frozen until the job either writes or spends its attempts.
  defp probe(record, reference, opts) do
    with {:ok, master_path} <- Storage.resolve_master(reference, storage_options(opts)),
         {:ok, media} <- Audio.probe(master_path) do
      {:ok, media}
    else
      {:error, reason} ->
        warning("master_unreadable", record.id, reason)
        {:error, :master_unavailable}
    end
  end

  # The pending write is the book's frozen draft in the master's own codec.
  # A book without marks can never grow them while the queue owns the job —
  # the draft is frozen — so there is nothing to retry.
  defp pending_chapters(record, media) do
    case Library.list_chapter_marks(record.id) do
      {:ok, []} ->
        {:discard, :no_marks}

      {:ok, marks} ->
        positions_ms = Enum.map(marks, & &1.position_ms)
        {:ok, chapters} = Library.chapter_write_plan(positions_ms, media.codec)
        {:ok, chapters}

      {:error, _error} ->
        {:error, :marks_unavailable}
    end
  end

  # The decision comes from the file itself: absent chapters are owed the
  # write, the pending chapters are already finished, and any other chapters
  # are never rewritten.
  defp write_decision(record, reference, chapters, opts) do
    case Media.chapters_state(reference, chapters, media_options(opts)) do
      {:ok, :absent} -> write_chapters(record, reference, chapters, opts)
      {:ok, :match} -> :ok
      {:ok, :mismatch} -> {:discard, :chapters_mismatch}
      {:error, reason} -> write_probe_failed(record, reason)
    end
  end

  defp write_chapters(record, reference, chapters, opts) do
    case Media.write_chapters(reference, chapters, media_options(opts)) do
      {:ok, _written} ->
        :ok

      {:error, reason} ->
        warning("write_failed", record.id, reason)
        {:error, reason}
    end
  end

  # The state probe failed, so the file's truth is unknown. Retrying is the
  # only honest answer: the next attempt asks again.
  defp write_probe_failed(record, reason) do
    warning("probe_failed", record.id, reason)
    {:error, reason}
  end

  # Every attempt is announced on the audiobook's own topic, success and
  # failure alike: the listening page rereads the book, and the derived
  # state it reads is the only truth either way. A missing registry
  # announces nothing — the write is already decided, and the next read
  # shows it either way.
  defp announce(audiobook_id) do
    with {:ok, topic} <- Library.audiobook_topic(audiobook_id) do
      PubSubBroadcast.broadcast(SoundShelf.PubSub, topic, {:chapters_changed, audiobook_id})
    end

    :ok
  end

  # The media options carry the worker's own storage root, so a technical
  # option can never redirect the write to another tree.
  defp media_options(opts) do
    opts
    |> Keyword.delete(:root)
    |> Keyword.merge(storage_options(opts))
  end

  defp storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end

  # The warnings stay bounded: an identifier, an event and a fixed reason.
  # No path, no raw diagnostic and no exception text is ever logged.
  defp warning(event, id, reason) when is_atom(reason) do
    Logger.warning("chapter_write_#{event} event=chapter_write_#{event} id=#{id} reason=#{reason}")
  end
end
