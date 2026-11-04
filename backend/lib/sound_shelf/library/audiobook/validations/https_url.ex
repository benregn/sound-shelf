defmodule SoundShelf.Library.Audiobook.Validations.HTTPSURL do
  @moduledoc """
  The Ash field validation of the ordinary-HTTPS URL rule.

  The rule itself is `SoundShelf.HTTPSURL.https_url?/1`, shared with the HLS
  client. The field it checks is configured per use, so the optional cover
  URL and the required playlist URL share this implementation.

  The check is on the URL alone: nothing is resolved, connected to or
  fetched, so it is not a network-safety control. The fetch-time checks of
  each consumer stay at their own network boundary.
  """

  use Ash.Resource.Validation

  alias SoundShelf.HTTPSURL

  @impl Ash.Resource.Validation
  def validate(changeset, opts, _context) do
    field = Keyword.fetch!(opts, :field)

    case Ash.Changeset.get_attribute(changeset, field) do
      url when is_binary(url) -> validate_url(url, field)
      _absent -> :ok
    end
  end

  defp validate_url(url, field) do
    if HTTPSURL.https_url?(url) do
      :ok
    else
      {:error, field: field, message: "must be an HTTPS URL without credentials"}
    end
  end
end
