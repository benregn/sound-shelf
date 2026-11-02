defmodule SoundShelf.Library.Audiobook.Validations.PlaylistURL do
  @moduledoc """
  Validates the stored playlist URL's syntax without requesting it.

  The syntax is the shared HTTPS-URL rule of `HTTPSURL`, which is the
  ordinary-HTTPS rule the producer's client applies to every request. The
  playlist itself is requested later, by the producer, outside every
  database transaction.
  """

  use Ash.Resource.Validation

  alias SoundShelf.Library.Audiobook.Validations.HTTPSURL

  @impl Ash.Resource.Validation
  def validate(changeset, _opts, context) do
    HTTPSURL.validate(changeset, [field: :playlist_url], context)
  end
end
