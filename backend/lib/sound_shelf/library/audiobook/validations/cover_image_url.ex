defmodule SoundShelf.Library.Audiobook.Validations.CoverImageURL do
  @moduledoc """
  Validates the stored cover URL's syntax without resolving or contacting it.

  The syntax is the shared HTTPS-URL rule of `HTTPSURL`. Network safety
  belongs to the separately approved cover-fetch boundary.
  """

  use Ash.Resource.Validation

  alias SoundShelf.Library.Audiobook.Validations.HTTPSURL

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, context) do
    HTTPSURL.validate(changeset, [field: :cover_image_url], context)
  end
end
