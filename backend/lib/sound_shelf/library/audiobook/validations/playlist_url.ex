defmodule SoundShelf.Library.Audiobook.Validations.PlaylistURL do
  @moduledoc """
  Validates the stored playlist URL's syntax without requesting it.

  The rule is the ordinary-HTTPS rule of the approved HLS producer, and the
  producer's client owns that rule: an HTTPS URL with a nonempty host, no
  credentials and either no port or the default port 443. The playlist itself
  is requested later, by the producer, outside every database transaction.
  """

  use Ash.Resource.Validation

  alias SoundShelf.HLS.Client

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :playlist_url) do
      url when is_binary(url) -> validate_url(url)
      _absent -> :ok
    end
  end

  defp validate_url(url) do
    case Client.validate_url(url) do
      :ok ->
        :ok

      {:error, _reason} ->
        {:error, field: :playlist_url, message: "must be an HTTPS URL without credentials"}
    end
  end
end
