defmodule SoundShelfWeb.YotoAuthController do
  @moduledoc """
  The browser boundary of the Yoto authorization-code flow.

  `POST /settings/yoto/connect` is the only way in: a GET cannot initiate,
  and the POST is CSRF-protected by the ordinary browser pipeline.
  `GET /settings/yoto/callback` is the fixed registered return path. All
  decisions of the flow itself — configuration validity, attempt lifecycle,
  outcome classification, exchange and save — belong to
  `SoundShelf.Yoto.ConnectFlow`; this controller only moves their results
  across the browser boundary.

  What crosses that boundary stays minimal. Only the opaque session binding
  enters the signed browser session; the state and verifier never leave
  the server. When a callback matched and consumed its attempt, the dead
  binding is dropped from the session — but a callback that matched
  nothing deletes nothing, so a confused or forged callback cannot take a
  legitimate in-flight attempt away from its own session. The connect
  answer is an empty-body redirect carrying the authorization URL in the
  Location header only: the rendered-body copy Phoenix's `redirect/2`
  would add is a second, avoidable copy of the state.

  Every callback outcome is a redirect to the clean settings URL with a
  fixed flash message. No callback query string, code, token, verifier or
  provider error description reaches the flash, the session or the rendered
  page; the redirect carries no-store and no-referrer headers because the
  callback URL itself held secrets.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Yoto.ConnectFlow

  @session_key "yoto_oauth_binding"

  # The verified route is compile-time checked against the router: a route
  # rename fails compilation rather than drifting from the flow's check.
  defp callback_path, do: ~p"/settings/yoto/callback"

  @doc """
  Starts one authorization attempt and sends the browser to the provider.
  """
  def connect(conn, _params) do
    case ConnectFlow.begin(callback_path(), get_session(conn, @session_key)) do
      {:ok, %{binding: binding, url: url}} ->
        conn
        |> put_session(@session_key, binding)
        |> put_resp_header("location", url)
        |> send_resp(:found, "")

      {:error, _invalid_configuration} ->
        unavailable(conn)
    end
  end

  @doc """
  Completes one authorization attempt, whatever its outcome.
  """
  def callback(conn, params) do
    conn = callback_headers(conn)

    case ConnectFlow.complete(callback_path(), get_session(conn, @session_key), params) do
      {:matched, outcome} ->
        conn
        |> delete_session(@session_key)
        |> respond(outcome)

      :no_match ->
        failure(conn)
    end
  end

  defp respond(conn, :connected), do: success(conn)
  defp respond(conn, :denied), do: denial(conn)
  defp respond(conn, :failed), do: failure(conn)

  defp callback_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp success(conn) do
    conn
    |> put_flash(:info, "Yoto connected.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp denial(conn) do
    conn
    |> put_flash(:info, "Yoto connection was not approved; nothing was connected.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp failure(conn) do
    conn
    |> put_flash(:error, "Yoto connection failed. No connection was stored.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp unavailable(conn) do
    conn
    |> put_flash(:error, "Yoto connection is unavailable.")
    |> redirect(to: ~p"/settings/yoto")
  end
end
