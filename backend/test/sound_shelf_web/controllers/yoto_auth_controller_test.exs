defmodule SoundShelfWeb.YotoAuthControllerTest do
  use SoundShelfWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.TokenClient

  setup :install_synthetic_vault

  setup do
    Req.Test.verify_on_exit!()
    Process.put({TokenClient, :req_options}, plug: {Req.Test, self()})
    :ok
  end

  defp connect(conn) do
    token = Plug.CSRFProtection.get_csrf_token()
    post(conn, ~p"/settings/yoto/connect", %{"_csrf_token" => token})
  end

  test "connect starts PKCE without placing the verifier in the browser response", %{conn: conn} do
    response = connect(conn)
    assert response.status == 302

    location = redirected_to(response)
    assert location =~ "https://login.yotoplay.com/authorize?"
    uri = URI.parse(location)
    query = URI.decode_query(uri.query)
    assert query["client_id"] == "synthetic-client-id"
    assert query["audience"] == "https://api.yotoplay.com"
    assert query["scope"] == "user:content:manage offline_access"
    assert query["code_challenge_method"] == "S256"
    assert query["state"]
    assert query["code_challenge"]
    refute location =~ "code_verifier"
    refute response.resp_body =~ "code_verifier"
  end

  test "missing and mismatched callback state returns bounded feedback", %{conn: conn} do
    response = get(conn, ~p"/settings/yoto/callback?code=synthetic-code&state=wrong")
    assert redirected_to(response) == ~p"/settings/yoto"
    assert get(recycle(response), ~p"/settings/yoto").status == 200
  end

  test "successful browser callback exchanges tokens and persists connected status", %{conn: conn} do
    Req.Test.stub(self(), fn request ->
      assert request.method == "POST"
      assert request.host == "login.yotoplay.com"
      assert request.request_path == "/oauth/token"
      form = request.body_params
      assert form["grant_type"] == "authorization_code"
      assert form["code"] == "synthetic-provider-code"
      assert form["code_verifier"]

      Req.Test.json(request, %{
        "access_token" => "synthetic-access-token",
        "refresh_token" => "synthetic-refresh-token",
        "expires_in" => 3600,
        "scope" => "offline_access user:content:manage"
      })
    end)

    connect_response = connect(conn)

    state =
      connect_response
      |> redirected_to()
      |> URI.parse()
      |> then(&URI.decode_query(&1.query)["state"])

    callback_url = ~p"/settings/yoto/callback?#{[code: "synthetic-provider-code", state: state]}"

    log =
      capture_log(fn ->
        callback_response = get(recycle(connect_response), callback_url)
        assert redirected_to(callback_response) == ~p"/settings/yoto"
        assert get(recycle(callback_response), ~p"/settings/yoto").status == 200
        refute callback_response.resp_body =~ "synthetic-provider-code"
        refute callback_response.resp_body =~ "synthetic-refresh-token"
      end)

    refute log =~ "synthetic-provider-code"
    refute log =~ "synthetic-refresh-token"
    assert {:ok, %{reconnect_required: false}} = SoundShelf.Yoto.connection_status()
  end

  test "expired callback state is rejected before contacting the provider", %{conn: conn} do
    Process.put(:yoto_exchange_count, 0)

    Req.Test.stub(self(), fn request ->
      Process.put(:yoto_exchange_count, Process.get(:yoto_exchange_count) + 1)
      Req.Test.json(request, %{})
    end)

    connect_response = connect(conn)

    state =
      connect_response
      |> redirected_to()
      |> URI.parse()
      |> then(&URI.decode_query(&1.query)["state"])

    :ok = OAuthAttempts.put(state, "expired-verifier", System.system_time(:second) - 1)

    callback_url = ~p"/settings/yoto/callback?#{[code: "synthetic-code", state: state]}"
    response = get(recycle(connect_response), callback_url)
    assert redirected_to(response) == ~p"/settings/yoto"
    assert get(recycle(response), ~p"/settings/yoto").status == 200
    assert Process.get(:yoto_exchange_count) == 0
  end

  test "callback state can only be exchanged once", %{conn: conn} do
    Process.put(:yoto_exchange_count, 0)

    Req.Test.stub(self(), fn request ->
      Process.put(:yoto_exchange_count, Process.get(:yoto_exchange_count) + 1)

      Req.Test.json(request, %{
        "access_token" => "synthetic-access-token",
        "refresh_token" => "synthetic-refresh-token",
        "expires_in" => 3600,
        "scope" => "offline_access user:content:manage"
      })
    end)

    connect_response = connect(conn)

    state =
      connect_response
      |> redirected_to()
      |> URI.parse()
      |> then(&URI.decode_query(&1.query)["state"])

    callback_url = ~p"/settings/yoto/callback?#{[code: "synthetic-code", state: state]}"

    assert redirected_to(get(recycle(connect_response), callback_url)) == ~p"/settings/yoto"
    rejected_replay = get(recycle(connect_response), callback_url)
    assert redirected_to(rejected_replay) == ~p"/settings/yoto"
    assert get(recycle(rejected_replay), ~p"/settings/yoto").status == 200
    assert Process.get(:yoto_exchange_count) == 1
  end

  test "callback secrets are absent from endpoint telemetry", %{conn: conn} do
    handler_id = "yoto-callback-telemetry-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:phoenix, :endpoint, :stop],
        fn _event, _measurements, metadata, test_pid ->
          send(test_pid, {:endpoint_metadata, metadata})
        end,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    callback_url =
      ~p"/settings/yoto/callback?#{[code: "private-code", state: "private-state", error_description: "private-error"]}"

    _response = get(conn, callback_url)

    assert_receive {:endpoint_metadata, %{conn: telemetry_conn}}
    assert telemetry_conn.query_string == ""
    assert telemetry_conn.params == %{}
    assert telemetry_conn.query_params == %{}
  end

  test "provider denial is redirected without reflecting callback details", %{conn: conn} do
    conn = connect(conn)

    response =
      get(
        recycle(conn),
        ~p"/settings/yoto/callback?error=access_denied&error_description=private"
      )

    assert redirected_to(response) == ~p"/settings/yoto"
    refute response.resp_body =~ "private"
  end
end
