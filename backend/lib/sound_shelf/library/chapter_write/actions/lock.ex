defmodule SoundShelf.Library.ChapterWrite.Actions.Lock do
  @moduledoc """
  The per-book row lock of chapter-write serialization.

  Mark commits and save enqueues both take this one audiobook-row lock before
  they commit. The lock is meaningful only for the duration of the caller's
  transaction: either a mark is already committed when the save reads the
  draft, or the save is already queued when the mark rechecks the draft
  inside the same lock. The lock itself is only the audiobook row; no
  filesystem work belongs inside either transaction.
  """

  use Ash.TypedStruct

  import Ecto.Query

  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Repo

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:locked, :not_found]]
  end

  @spec run(String.t()) :: struct()
  def run(audiobook_id) when is_binary(audiobook_id) do
    query =
      from(audiobook in Audiobook,
        where: audiobook.id == ^audiobook_id,
        select: audiobook.id,
        lock: "FOR UPDATE"
      )

    case Repo.one(query) do
      nil -> %__MODULE__{outcome: :not_found}
      _id -> %__MODULE__{outcome: :locked}
    end
  end
end
