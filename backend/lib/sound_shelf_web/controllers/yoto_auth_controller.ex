defmodule SoundShelfWeb.YotoAuthController do
  use SoundShelfWeb, :controller

  alias SoundShelf.Yoto

  @state_key "yoto_oauth_state"

  def connect(conn, _params) do
    case Yoto.begin_authorization() do
      {:ok, url, state} ->
        conn |> put_session(@state_key, state) |> redirect(external: url)

      {:error, _reason} ->
        conn |> put_session(:yoto_feedback, "unavailable") |> redirect(to: ~p"/settings/yoto")
    end
  end

  def callback(conn, params) do
    session_state = get_session(conn, @state_key)
    conn = delete_session(conn, @state_key)

    feedback =
      with %{"state" => state, "code" => code} <- params,
           true <- secure_equal?(state, session_state),
           :ok <- Yoto.complete_authorization(state, code) do
        "connected"
      else
        _failure -> "failed"
      end

    conn
    |> redact_callback_request()
    |> put_session(:yoto_feedback, feedback)
    |> redirect(to: ~p"/settings/yoto")
  end

  # Plug.Telemetry includes the returned conn in endpoint stop metadata. Remove
  # the callback query and parsed params so subscribers cannot observe secrets.
  defp redact_callback_request(conn) do
    %{conn | query_string: "", params: %{}, query_params: %{}}
  end

  defp secure_equal?(a, b) when is_binary(a) and is_binary(b) and byte_size(a) == byte_size(b),
    do: Plug.Crypto.secure_compare(a, b)

  defp secure_equal?(_a, _b), do: false
end
