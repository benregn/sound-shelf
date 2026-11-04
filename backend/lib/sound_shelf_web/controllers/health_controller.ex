defmodule SoundShelfWeb.HealthController do
  @moduledoc """
  Answers the readiness probe of a deployment.

  The endpoint runs one bounded query against the database. It answers `200`
  with `{"status":"ok","commit":"<sha>"}` when the query succeeds and `503`
  with `{"status":"unavailable","commit":"<sha>"}` when the database cannot
  be reached. The commit is the sha of the source the build was made from,
  or `unknown` when the build did not name one, so a deployment can be
  checked against the commit it was built from. The answer carries no
  diagnostic, no exception and no detail of the database, so the probe
  cannot tell a reader anything about the deployment.

  The route lives outside the browser pipeline, so the probe needs no
  session, no cookie and no CSRF token.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Repo

  def show(conn, _params) do
    commit = Application.get_env(:sound_shelf, :commit_sha, "unknown")

    case Ecto.Adapters.SQL.query(Repo, "SELECT 1", []) do
      {:ok, _result} ->
        json(conn, %{status: "ok", commit: commit})

      {:error, _reason} ->
        conn
        |> put_status(:service_unavailable)
        |> json(%{status: "unavailable", commit: commit})
    end
  end
end
