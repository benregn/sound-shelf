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
  alias SoundShelf.Library.ChapterWrite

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
         {:ok, path} <- master(audiobook_id, storage_root),
         {:ok, media} <- probe(path),
         :ok <- no_embedded_chapters(media) do
      {:ok, media}
    end
  end

  @doc """
  Rechecks inside the mark transaction that the draft is still editable.

  The probe belongs outside the transaction, but the queue ordering does not:
  this check first takes the same per-book row lock the save enqueue takes,
  then reads the latest operation inside that serialization point. A mark or
  unmark serialized before the save is included in the draft the save reads;
  one serialized after it is refused instead of committing underneath the
  frozen write.
  """
  @spec verify_still_editable(String.t()) :: :ok | {:error, atom()}
  def verify_still_editable(audiobook_id) do
    with :ok <- ChapterWrite.lock_for_update(audiobook_id) do
      not_frozen(audiobook_id)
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

  defp not_frozen(audiobook_id) do
    if ChapterWrite.draft_frozen?(audiobook_id) do
      {:error, :saving}
    else
      :ok
    end
  end

  # The owned ready master, resolved by the library's own action. The
  # resolution reads the record's own state, so a processing or failed book
  # is refused before any file is probed.
  defp master(audiobook_id, storage_root) do
    private_arguments =
      if is_binary(storage_root), do: %{storage_root: storage_root}, else: %{}

    case Library.master_download(audiobook_id, private_arguments: private_arguments) do
      {:ok, %{outcome: :available, path: path}} when is_binary(path) -> {:ok, path}
      {:ok, %{outcome: :not_found}} -> {:error, :not_found}
      {:ok, %{outcome: :not_ready}} -> {:error, :not_ready}
      {:ok, %{outcome: :unavailable}} -> {:error, :master_unavailable}
    end
  end

  defp probe(path) do
    case Audio.probe(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:error, :invalid_media}
    end
  end

  # While the queue owns the book's write job the draft is frozen: the
  # write belongs to the marks it was started from, and an edit underneath
  # it would never reach the file. The state is read from the queue itself,
  # so a crashed writer is rescuable instead of wedged.
  defp not_saving(audiobook_id) do
    if ChapterWrite.saving?(audiobook_id) do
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
end
