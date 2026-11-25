defmodule SoundShelfWeb.YotoAuthController do
  use SoundShelfWeb, :controller

  alias SoundShelf.Yoto.ConnectFlow

  @session_key "yoto_oauth_binding"

  defp callback_path, do: ~p"/settings/yoto/callback"

  def connect(conn, _params) do
    case ConnectFlow.begin(callback_path(), get_session(conn, @session_key)) do
      {:ok, %{binding: binding, url: url}} ->
        conn
        |> put_session(@session_key, binding)
        |> put_resp_header("location", url)
        # Phoenix's redirect/2 would duplicate the state-bearing URL in an HTML body.
        |> send_resp(:found, "")

      {:error, _invalid_configuration} ->
        unavailable(conn)
    end
  end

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
