defmodule SoundShelf.Library.Audiobook.Validations.CoverImageURL do
  @moduledoc """
  Validates the stored cover URL's syntax without resolving or contacting it.

  Network safety belongs to the separately approved cover-fetch boundary.
  """

  use Ash.Resource.Validation

  @host_pattern ~r/\A(?:[A-Za-z0-9.-]+|\[[0-9A-Fa-f:.]+\])\z/

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, _context) do
    case Ash.Changeset.get_attribute(changeset, :cover_image_url) do
      url when is_binary(url) -> validate_url(url)
      _absent -> :ok
    end
  end

  defp validate_url(url) do
    if valid_https_uri?(URI.parse(url)),
      do: :ok,
      else: {:error, field: :cover_image_url, message: "must be an HTTPS URL without credentials"}
  end

  defp valid_https_uri?(%URI{scheme: "https", host: host, userinfo: nil}) when is_binary(host),
    do: Regex.match?(@host_pattern, host)

  defp valid_https_uri?(_uri), do: false
end
