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
  the mark being destroyed — never input of the caller.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidAttribute
  alias SoundShelf.Library.ChapterMark.Changes.MasterEligibility

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_transaction(changeset, fn changeset ->
      audiobook_id = changeset.data.audiobook_id
      storage_root = Ash.Changeset.get_argument(changeset, :storage_root)

      case MasterEligibility.verify(audiobook_id, storage_root) do
        {:ok, _media} -> changeset
        {:error, code} -> Ash.Changeset.add_error(changeset, refusal(code))
      end
    end)
  end

  defp refusal(code) do
    InvalidAttribute.exception(
      field: :audiobook_id,
      message: MasterEligibility.message(code),
      vars: [code: code]
    )
  end
end
