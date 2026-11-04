defmodule SoundShelfWeb.HealthController do
  @moduledoc """
  Answers the readiness probe of a deployment.

  The endpoint runs one bounded query against the database. It answers `200`
  with `ok` when the query succeeds and `503` with `unavailable` when the
  database cannot be reached. The answer carries no diagnostic, no exception
  and no detail of the database, so the probe cannot tell a reader anything
  about the deployment.

  The route lives outside the browser pipeline, so the probe needs no
  session, no cookie and no CSRF token.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Repo

  def show(conn, _params) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT 1", []) do
      {:ok, _result} -> send_resp(conn, :ok, "ok")
      {:error, _reason} -> send_resp(conn, :service_unavailable, "unavailable")
    end
  end
end
