defmodule SoundShelf.Library.ChapterMark.Changes.ValidateUnmarkableBook do
  @moduledoc """
  Validates that the book of a chapter mark is still editable when the mark
  is unmarked.

  Unmarking is an edit of the draft review exactly like marking, so it is
  gated by the same master eligibility: a stale page must not keep editing
  a book whose master gained embedded chapters after the page loaded,
  because embedded chapters are what a finished book looks like. The
  validation runs in a `before_transaction` hook, so the probe stays
  outside the short database transaction, and it reads the audiobook of
  the mark being destroyed — never input of the caller. Inside the
  transaction the same per-book lock and queue recheck as marking keeps an
  unmark from committing underneath a write that has already frozen the
  draft.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidAttribute
  alias SoundShelf.Library.ChapterMark.Changes.MasterEligibility

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_transaction(&validate_before_transaction/1)
    |> Ash.Changeset.before_action(fn changeset ->
      case MasterEligibility.verify_still_editable(
             changeset.data.audiobook_id,
             changeset.context[:chapter_write_terminal_write_id]
           ) do
        :ok -> changeset
        {:error, code} -> Ash.Changeset.add_error(changeset, refusal(code))
      end
    end)
  end

  defp validate_before_transaction(changeset) do
    audiobook_id = changeset.data.audiobook_id
    storage_root = Ash.Changeset.get_argument(changeset, :storage_root)

    case MasterEligibility.verify(audiobook_id, storage_root) do
      {:ok, _media} ->
        after_probe_hook()
        revalidate_terminal_change(changeset, audiobook_id, storage_root)

      {:error, code} ->
        Ash.Changeset.add_error(changeset, refusal(code))
    end
  end

  defp revalidate_terminal_change(changeset, audiobook_id, storage_root) do
    case MasterEligibility.revalidate_terminal_write(audiobook_id, storage_root) do
      {:ok, terminal_write_id} ->
        Ash.Changeset.put_context(
          changeset,
          :chapter_write_terminal_write_id,
          terminal_write_id
        )

      {:error, code} ->
        Ash.Changeset.add_error(changeset, refusal(code))
    end
  end

  # Test seam only: a controlled race can pause after the outside-transaction
  # probe and before the transaction begins. Production never installs it.
  defp after_probe_hook do
    case Process.get({__MODULE__, :after_probe}) do
      fun when is_function(fun, 0) -> fun.()
      _none -> :ok
    end
  end

  defp refusal(code) do
    InvalidAttribute.exception(
      field: :audiobook_id,
      message: MasterEligibility.message(code),
      vars: [code: code]
    )
  end
end
