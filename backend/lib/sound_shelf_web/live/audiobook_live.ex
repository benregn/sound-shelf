defmodule SoundShelfWeb.AudiobookLive do
  @moduledoc """
  Shared behavior of the audiobook pages.

  Every audiobook page names its audiobook in the URL, and the ID is the
  only input of the lookup: an ID that names no audiobook — whether it is
  simply unknown or not even a well-formed ID — is the not-found response
  of the page, never a malformed-input error of the client.
  """

  alias SoundShelf.Library

  @doc """
  Reads the audiobook of one audiobook page or raises the page's not-found.

  Only a missing record or an unparseable ID is normalized to the not-found
  response. A failure of the read itself is raised as it is, so it never
  looks like a missing record.
  """
  def get_or_not_found!(id) do
    case Library.get_audiobook(id) do
      {:ok, audiobook} ->
        audiobook

      {:error, error} ->
        if lookup_failure?(error) do
          raise(Ash.Error.Query.NotFound,
            resource: Library.Audiobook,
            primary_key: %{id: id}
          )
        else
          raise(error)
        end
    end
  end

  # AshPhoenix maps Ash errors to plug statuses, so a wrapped `NotFound`
  # already classifies itself as 404; only the malformed-ID special case
  # still needs matching by hand.
  defp lookup_failure?(error) do
    Plug.Exception.status(error) == 404 or malformed_id?(error)
  end

  # An unparsable ID arrives wrapped as `InvalidArgument` on the `:id` field,
  # which AshPhoenix maps to 400; naming no record still answers 404 here.
  defp malformed_id?(%Ash.Error.Invalid{errors: [_first | _rest] = errors}) do
    Enum.all?(errors, &match?(%Ash.Error.Query.InvalidArgument{field: :id}, &1))
  end

  defp malformed_id?(_error), do: false
end
