defmodule SoundShelfWeb.JsonApiRouter do
  @moduledoc """
  The JSON:API boundary of the extension.

  The Phoenix router forwards `/api` to this router and the endpoint gate
  has already passed or refused the request. No domain or resource declares
  JSON:API routes yet, so every protected request reaches the native
  not-found; enabling one later is an explicit `routes` entry, not wiring.
  """

  use AshJsonApi.Router,
    domains: [SoundShelf.Library],
    prefix: "/api"
end
