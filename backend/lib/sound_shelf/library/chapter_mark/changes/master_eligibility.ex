defmodule SoundShelf.Library.ChapterMark.Changes.MasterEligibility do
  @moduledoc """
  The master eligibility every chapter-mark write is checked against.

  Marking and unmarking are both edits of the one draft review, so both are
  gated by the same eligibility: the audiobook must exist and be ready, its
  owned master must resolve and probe, and the master must not carry
  embedded chapters. The embedded-chapters refusal is what keeps a saved
  book uneditable in this release, because chapters written to the file are
  embedded chapters — and it applies to unmarking exactly as to marking,
  or a stale page could keep editing a finished book.

  The verification reads the master itself through the library's own
  owned-master resolution and the audio substrate. It never trusts a
  position, a duration, a path or a chapter list of the caller.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Library

  @doc """
  Verifies the master of one audiobook is eligible for review edits.

  Returns the probed media of the eligible master so the caller can check
  its own bounds against it, or the fixed refusal code. The storage root is
  the trusted per-call root of the tests; production passes nil and the
  resolution uses the configured root.

  A book the queue is still saving is refused before anything is probed:
  the write in flight belongs to the marks it was started from, so the
  draft stays frozen until the job finishes or fails. This check is what
  makes the saving state uneditable; the embedded-chapters check after it
  keeps the saved state uneditable.
  """
  @spec verify(String.t(), String.t() | nil) :: {:ok, map()} | {:error, atom()}
  def verify(audiobook_id, storage_root) do
    with :ok <- not_saving(audiobook_id),
         {:ok, media} <- probed_master(audiobook_id, storage_root),
         :ok <- no_embedded_chapters(media) do
      {:ok, media}
    end
  end

  @doc """
  Re-probes the master when the latest write is already terminal.

  A discarded or cancelled write is not proof that replacement did not
  happen: the job may have atomically replaced the master and then exhausted
  its attempts in the post-replacement sync or probe. A review edit whose
  first probe began before that job therefore cannot trust the old probe.
  When such a terminal write is present this check verifies the actual
  master again, still outside the database transaction, and returns the
  terminal job identity the in-transaction recheck must still see.
  """
  @spec revalidate_terminal_write(String.t(), String.t() | nil) ::
          {:ok, integer() | nil} | {:error, atom()}
  def revalidate_terminal_write(audiobook_id, storage_root) do
    state = write_state(audiobook_id)

    if is_integer(state.terminal_write_id) do
      with {:ok, _media} <- verify(audiobook_id, storage_root) do
        {:ok, state.terminal_write_id}
      end
    else
      {:ok, nil}
    end
  end

  @doc """
  Rechecks inside the mark transaction that the draft is still editable.

  The probe belongs outside the transaction, but the queue ordering does not:
  this check first takes the same per-book row lock the save enqueue takes,
  then reads the latest operation inside that serialization point. A mark or
  unmark serialized before the save is included in the draft the save reads;
  one serialized after it is refused instead of committing underneath the
  frozen write. The terminal write identity must also be the one the
  outside-transaction revalidation probed; a different terminal write means
  the probe is obsolete and the edit is refused rather than trusted.
  """
  @spec verify_still_editable(String.t(), integer() | nil) :: :ok | {:error, atom()}
  def verify_still_editable(audiobook_id, terminal_write_id) do
    with :ok <- lock_for_update(audiobook_id) do
      state = write_state(audiobook_id)

      cond do
        state.draft_frozen ->
          {:error, :saving}

        state.terminal_write_id == terminal_write_id ->
          :ok

        true ->
          {:error, :saving}
      end
    end
  end

  @doc "The fixed message of one refusal code."
  @spec message(atom()) :: String.t()
  def message(:not_found), do: "Audiobook not found"
  def message(:not_ready), do: "Audiobook is not ready"
  def message(:master_unavailable), do: "The master file is missing or unreadable"
  def message(:invalid_media), do: "The master audio could not be validated"
  def message(:embedded_chapters), do: "The master already has embedded chapters"
  def message(:saving), do: "The chapters of this audiobook are being saved"

  # The owned ready master, resolved and probed by the library's own
  # composition. The composition reads the record's own state, so a
  # processing or failed book is refused before any file is probed, and its
  # outcome vocabulary is already the eligibility's own. The probe it speaks
  # with is the eligibility's own gate: a master that cannot even be opened,
  # or that holds nothing, is the bounded unavailability the resolution
  # always promised rather than invalid media — exactly as the served
  # resolution ordered it before the composition — and only a failure of
  # the probe itself is invalid media.
  defp probed_master(audiobook_id, storage_root) do
    private_arguments = %{probe: &eligibility_probe/1}

    private_arguments =
      if is_binary(storage_root) do
        Map.put(private_arguments, :storage_root, storage_root)
      else
        private_arguments
      end

    case Library.probed_master(audiobook_id, private_arguments: private_arguments) do
      {:ok, %{outcome: :available, media: media}} -> {:ok, media}
      {:ok, %{outcome: outcome}} -> {:error, outcome}
    end
  end

  # The gate the eligibility probes through. An unreadable or empty master
  # is never probed: it is the master itself that is unavailable, and the
  # review stays editable for no one while the file cannot even be read.
  defp eligibility_probe(path) do
    with :ok <- readable(path) do
      case Audio.probe(path) do
        {:ok, media} -> {:ok, media}
        {:error, _reason} -> {:error, :invalid_media}
      end
    end
  end

  # The master has to be readable and it has to hold something, exactly the
  # served resolution's own availability contract: open failure is
  # unavailable, and so is a master that holds no bytes at all.
  defp readable(path) do
    case File.open(path, [:read, :binary, :non_blocking]) do
      {:ok, file} ->
        size = :file.position(file, :eof)
        _closed = File.close(file)

        case size do
          {:ok, bytes} when is_integer(bytes) and bytes > 0 -> :ok
          _empty_or_unknown -> {:error, :master_unavailable}
        end

      {:error, _reason} ->
        {:error, :master_unavailable}
    end
  end

  # While the queue owns the book's chapter operation the draft is frozen:
  # the operation belongs to the marks it was started from, and an edit
  # underneath it would never reach the file. The state is read from the
  # queue itself, so a crashed writer is rescuable instead of wedged.
  defp not_saving(audiobook_id) do
    if write_state(audiobook_id).saving do
      {:error, :saving}
    else
      :ok
    end
  end

  # The chapter helper exists for chapterless books. Embedded chapters are
  # also what a successful write looks like, so this refusal is what keeps a
  # saved book uneditable in this release.
  defp no_embedded_chapters(media) do
    case Map.get(media, :chapters) do
      [] -> :ok
      nil -> :ok
      _chapters -> {:error, :embedded_chapters}
    end
  end

  defp lock_for_update(audiobook_id) do
    case Library.lock_chapter_write(audiobook_id) do
      {:ok, %{outcome: :locked}} -> :ok
      {:ok, %{outcome: :not_found}} -> {:error, :not_found}
    end
  end

  defp write_state(audiobook_id) do
    {:ok, state} = Library.chapter_write_state(audiobook_id)
    state
  end
end
