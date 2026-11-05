defmodule SoundShelfWeb.JsonApiRouter do
  @moduledoc """
  The JSON:API router of the backend's HTTP boundary.

  The Phoenix router forwards `/api` here. Only the domain's allowlisted
  routes exist; every other path under `/api` is a JSON:API not-found.
  """

  use AshJsonApi.Router,
    domains: [SoundShelf.Library],
    prefix: "/api"
end
