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

  The worker keeps job policy only. It resolves the book's owned master
  reference, fetches the frozen draft positions and makes one media operation
  call. The media operation itself probes the master once, derives the write
  plan, classifies the file, remuxes or restores it and answers the outcome:

  - `:written` and `:already_written` both finish a write. The second is the
    recovery of an attempt interrupted after the replacement.
  - `:chapters_mismatch` is refused forever: rewriting would silently replace
    chapters the write never produced, so the job is discarded instead of
    retried.
  - `:restored` finishes a restore.
  - `:already_chapterless` means a first restore attempt was never owed and
    is discarded as `:not_saved`; on a later attempt it means an earlier
    restore was interrupted after the atomic replacement, so the job finishes
    without renaming anything again.

  A failure before either replacement — a failed probe, remux, verification
  or sync — is an ordinary error and the job retries. A failure after the
  replacement is indistinguishable from success at the queue, so the next
  attempt's file classification finishes the job without writing or restoring
  again. A missing restore backup is the permanent `:no_backup` discard.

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

  alias SoundShelf.Library
  alias SoundShelf.Media
  alias SoundShelf.PubSubBroadcast

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: perform(job, [])

  @doc """
  Runs the job with trusted per-call options.

  A write job carries nothing but the audiobook ID; a restore job adds only
  the validated `"restore"` operation. The options are application code for
  this call, never job arguments: the `:root` is the storage root and the
  rest are the media operation's own technical options.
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
  `:root` is the storage root; the rest reaches the media operation.
  """
  @spec write_audiobook(String.t(), keyword()) :: :ok | {:error, atom()} | {:discard, atom()}
  def write_audiobook(audiobook_id, opts \\ []) do
    result = write(audiobook_id, opts)
    announce(audiobook_id)
    result
  end

  defp write(audiobook_id, opts) do
    with {:ok, reference} <- ready_master(audiobook_id, opts),
         {:ok, positions_ms} <- draft_positions(audiobook_id) do
      write_operation(audiobook_id, reference, positions_ms, opts)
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
    with {:ok, reference} <- ready_master(audiobook_id, opts) do
      restore_operation(audiobook_id, reference, attempt, opts)
    end
  end

  # The media operation owns the file decision. The worker only maps that
  # decision onto queue semantics: finished writes are success, foreign
  # chapters are a permanent refusal and machinery errors retry.
  defp write_operation(audiobook_id, reference, positions_ms, opts) do
    case Media.write_chapters(reference, positions_ms, media_options(opts)) do
      {:ok, %{outcome: outcome}} when outcome in [:written, :already_written] ->
        :ok

      {:ok, %{outcome: :chapters_mismatch}} ->
        {:discard, :chapters_mismatch}

      {:error, {:initial_probe, reason}} ->
        initial_probe_failed(audiobook_id, reason)

      {:error, reason} ->
        operation_failed(audiobook_id, reason)
    end
  end

  # A chapterless master on a first restore attempt means no restore was
  # owed, so it is refused. On a later attempt the same file means an earlier
  # attempt was interrupted after the atomic replacement: the restore is
  # already finished and must not be performed again.
  defp restore_operation(audiobook_id, reference, attempt, opts) do
    case Media.restore_original_master(reference, media_options(opts)) do
      {:ok, %{outcome: :restored}} ->
        :ok

      {:ok, %{outcome: :already_chapterless}} ->
        if attempt > 1 do
          :ok
        else
          {:discard, :not_saved}
        end

      {:error, :backup_missing} ->
        {:discard, :no_backup}

      {:error, {:initial_probe, reason}} ->
        initial_probe_failed(audiobook_id, reason)

      {:error, reason} ->
        operation_failed(audiobook_id, reason)
    end
  end

  # The shared resolution reloads the record, accepts only a ready record,
  # builds the owned reference and revalidates the owned master. A book that
  # is absent or not ready can never become writable by retrying, so the job
  # is discarded instead of spending attempts on it. Every other resolution
  # failure is retriable as the master's one unavailability, exactly as the
  # master-read composition presented it.
  defp ready_master(audiobook_id, opts) do
    case Library.ready_master(audiobook_id, private_arguments: storage_private_arguments(opts)) do
      {:ok, %{outcome: :available, reference: reference}} ->
        {:ok, reference}

      {:ok, %{outcome: :not_found}} ->
        {:discard, :unknown_audiobook}

      {:ok, %{outcome: :not_ready}} ->
        {:discard, :not_ready}

      {:ok, %{outcome: :master_unavailable, reason: reason}} ->
        warning(audiobook_id, reason)
        {:error, :master_unavailable}
    end
  end

  # The pending write is the book's frozen draft. A book without marks can
  # never grow them while the queue owns the job — the draft is frozen — so
  # there is nothing to retry.
  defp draft_positions(audiobook_id) do
    case Library.list_chapter_marks(audiobook_id) do
      {:ok, []} ->
        {:discard, :no_marks}

      {:ok, marks} ->
        {:ok, Enum.map(marks, & &1.position_ms)}

      {:error, _error} ->
        {:error, :marks_unavailable}
    end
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
    case storage_root(opts) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end

  defp storage_root(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> root
      _root -> nil
    end
  end

  # The resolution reads the same root as the storage options of this call.
  defp storage_private_arguments(opts) do
    case storage_root(opts) do
      root when is_binary(root) -> %{storage_root: root}
      _root -> %{}
    end
  end

  # The initial probe belonged to the master-read composition before the
  # operations were deepened. Its worker-facing answer stays the old
  # retriable master unavailability, while the warning keeps the concrete
  # probe atom the operation carried across the boundary.
  defp initial_probe_failed(audiobook_id, reason) do
    warning(audiobook_id, reason)
    {:error, :master_unavailable}
  end

  defp operation_failed(audiobook_id, reason) do
    warning(audiobook_id, reason)
    {:error, reason}
  end

  # The warning stays bounded: an identifier, one generic event and the fixed
  # reason atom. No path, no raw diagnostic and no exception text is logged.
  defp warning(id, reason) when is_atom(reason) do
    Logger.warning("chapter_write_operation_failed event=chapter_write_operation_failed id=#{id} reason=#{reason}")
  end
end
