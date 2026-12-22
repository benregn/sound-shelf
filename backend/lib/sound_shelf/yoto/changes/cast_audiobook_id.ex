defmodule SoundShelf.Yoto.Changes.CastAudiobookId do
  @moduledoc """
  Shared audiobook-ID normalization for acceptance actions.

  Acceptance takes the ID as a string so malformed input receives the same
  bounded not-found refusal as an unknown ID rather than a type-cast error.
  """

  alias Ash.Error.Changes.InvalidArgument

  @doc """
  Casts the `:audiobook_id` argument into the changeset attribute.

  A missing or nil argument passes through unchanged; a malformed string
  adds the not-found refusal.
  """
  @spec cast(Ash.Changeset.t()) :: Ash.Changeset.t()
  def cast(changeset) do
    case Ash.Changeset.get_argument(changeset, :audiobook_id) do
      nil ->
        changeset

      audiobook_id when is_binary(audiobook_id) ->
        case Ecto.UUID.cast(audiobook_id) do
          {:ok, uuid} -> Ash.Changeset.change_attribute(changeset, :audiobook_id, uuid)
          :error -> Ash.Changeset.add_error(changeset, not_found_error())
        end
    end
  end

  defp not_found_error do
    InvalidArgument.exception(
      field: :audiobook_id,
      message: "Audiobook not found",
      vars: [code: :not_found]
    )
  end
end
