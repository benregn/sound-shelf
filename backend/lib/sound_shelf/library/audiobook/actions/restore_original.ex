defmodule SoundShelf.Library.Audiobook.Actions.RestoreOriginal do
  @moduledoc """
  The trusted start of one audiobook's original-file restore.

  The audiobook ID is the only ordinary input. No caller chooses a path, a
  backup, a file or a job: the restore belongs to the book's own master and
  to the backup the chapter write kept inside that book's owned directory.

  The action reads the truth before it starts anything:

  - the book must exist and be ready;
  - neither a chapter write nor a restore may still be owned by the queue;
  - the master must resolve and probe, and it must carry embedded chapters —
    a chapterless master is already a draft, so there is nothing to restore;
  - the book's `.pre-chapters` backup must still exist, and the action
    claims it with a fresh private hard link before accepting the restore.
    Once acceptance succeeds the monthly sweep can remove the expired backup
    name without destroying the original the worker will use. Once no backup
    or claim remains, the original is permanently unavailable.

  The restore itself runs in the same per-book worker as the chapter write.
  The job is unique on the book for as long as the queue owns it, so a save
  and a restore can never interleave underneath either operation. The job
  carries nothing but the audiobook ID and the validated restore operation.

  Nothing about the record changes: the write state is derived, never stored.
  Once the restored chapterless master replaces the chaptered file, the same
  derivation that made the saved book read-only makes it a draft again.
  """

  use Ash.TypedStruct

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook.Actions.ReadyMaster
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.Storage

  require Logger

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [
        one_of: [
          :started,
          :no_backup,
          :not_found,
          :not_ready,
          :not_saved,
          :master_unavailable,
          :invalid_media,
          :saving
        ]
      ]
  end

  @doc """
  Starts the original-file restore of one audiobook, or refuses it with the
  fixed outcome of the truth that refuses it.
  """
  @spec run(String.t(), String.t() | nil) :: {:ok, struct()} | {:error, atom()}
  def run(audiobook_id, storage_root) when is_binary(audiobook_id) do
    case restore(audiobook_id, storage_root) do
      :ok -> {:ok, struct!(__MODULE__, outcome: :started)}
      {:refused, outcome} -> {:ok, struct!(__MODULE__, outcome: outcome)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp restore(audiobook_id, storage_root) do
    with :ok <- not_saving(audiobook_id),
         {:ok, reference, _master_path, path} <- ready_master(audiobook_id, storage_root),
         {:ok, media} <- probe(path),
         :ok <- chaptered(media),
         :ok <- claim_backup(reference, storage_root) do
      enqueue(audiobook_id)
    end
  end

  # The shared resolution reloads the audiobook, accepts only a ready record
  # and revalidates the owned master. Every failure of that truth is one
  # fixed restore refusal; the action never exposes a path or storage detail.
  defp ready_master(audiobook_id, storage_root) do
    case ReadyMaster.resolve(audiobook_id, storage_root) do
      {:ok, reference, master_path, path} ->
        {:ok, reference, master_path, path}

      {:error, reason} when reason in [:not_found, :not_ready] ->
        {:refused, reason}

      {:error, _reason} ->
        {:refused, :master_unavailable}
    end
  end

  # The queue owns writes and restores of the same book under one uniqueness
  # key. While either is active the other is refused; the unique insert below
  # is the backstop that closes the race.
  defp not_saving(audiobook_id) do
    {:ok, state} = Library.chapter_write_state(audiobook_id)

    if state.saving do
      {:refused, :saving}
    else
      :ok
    end
  end

  # The master itself decides whether a restore is meaningful. A probe
  # failure is a fixed invalid-media refusal; no path or chapter state of
  # the caller is ever trusted.
  defp probe(path) do
    case Audio.probe(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:refused, :invalid_media}
    end
  end

  # A chapterless master already is the restored state. A fresh restore
  # request is refused instead of reporting a restore it never performed; the
  # worker treats only a retry after its own interruption as finished.
  defp chaptered(media) do
    case Map.get(media, :chapters) do
      chapters when chapters in [[], nil] -> {:refused, :not_saved}
      _chapters -> :ok
    end
  end

  # The backup must exist and be claimed before a restore is started. The
  # fresh hard-link claim is the protection of the accepted restore: once it
  # exists, the monthly sweep can remove the expired backup name without
  # destroying the original the worker will verify. A missing backup is a
  # permanent refusal: the sweep never removes only some of the bytes and it
  # never creates a backup, so retrying cannot bring it back.
  defp claim_backup(reference, storage_root) do
    case Storage.claim_chapter_backup(reference, storage_options(storage_root)) do
      {:ok, _claim} -> :ok
      {:error, :backup_missing} -> {:refused, :no_backup}
      {:error, reason} -> {:error, reason}
    end
  end

  # The job carries nothing but the audiobook ID and the validated restore
  # operation. Save jobs written before the restore existed carry only the ID
  # and are still chapter writes. Both shapes share the worker's per-book
  # uniqueness key, so either job blocks the other for as long as the queue
  # owns it.
  defp enqueue(audiobook_id) do
    job = ChapterWriteWorker.new(%{"audiobook_id" => audiobook_id, "operation" => "restore"})

    case Oban.insert(job) do
      {:ok, %{conflict?: false}} ->
        :ok

      {:ok, %{conflict?: true}} ->
        {:refused, :saving}

      {:error, _changeset} ->
        Logger.warning("chapter_restore_enqueue_failed event=chapter_restore_enqueue_failed id=#{audiobook_id}")

        {:error, :enqueue_failed}
    end
  end

  defp storage_options(storage_root) when is_binary(storage_root), do: [root: storage_root]
  defp storage_options(_storage_root), do: []
end
