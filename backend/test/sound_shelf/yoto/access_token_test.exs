defmodule SoundShelf.Yoto.AccessTokenTest do
  @moduledoc """
  Verifies token reuse, one refresh that saves the rotated pair before use, and
  reconnect-required on refused, ambiguous or unsaved rotations without resending the
  old refresh token. Synthetic canaries only.
  """
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.Vault

  setup :install_synthetic_vault

  setup do
    Req.Test.verify_on_exit!()
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})
    :ok
  end

  @old_pair %{access_token: "old-access-canary", refresh_token: "old-refresh-canary"}
  @new_access "new-access-canary"
  @new_refresh "new-refresh-canary"
  @scopes ["user:content:manage", "user:content:view", "offline_access"]
  @expired ~U[2020-01-01 00:00:00Z]
  @unexpired ~U[2030-01-01 00:00:00Z]

  describe "unexpired token" do
    test "an unexpired token is reused without contacting the provider" do
      {:ok, _row} = save(@unexpired)
      stub_refresh(200, token_response())

      assert {:ok, "old-access-canary"} = AccessToken.fetch()
      refute_received {:refresh_request, _request}
    end
  end

  describe "expired token" do
    test "an expired token is refreshed once and the rotated pair is saved before use" do
      {:ok, _row} = save(@expired)
      stub_refresh(200, token_response())

      assert {:ok, @new_access} = AccessToken.fetch()

      assert_received {:refresh_request, request}
      assert request.method == "POST"
      assert request.host == "login.yotoplay.com"
      assert request.path == "/oauth/token"

      assert request.form == %{
               "grant_type" => "refresh_token",
               "client_id" => "synthetic-client-id",
               "refresh_token" => "old-refresh-canary"
             }

      assert request.in_transaction? == false
      assert request.marked? == true

      stored = row()
      refute stored.reconnect_required
      assert DateTime.compare(stored.expires_at, DateTime.utc_now()) == :gt

      assert Ash.load!(stored, :tokens).tokens == %{
               access_token: @new_access,
               refresh_token: @new_refresh
             }

      assert {:ok, @new_access} = AccessToken.fetch()
      refute_received {:refresh_request, _request}
    end

    test "a token inside the expiry margin is refreshed" do
      {:ok, _row} = save(DateTime.add(DateTime.utc_now(), 30))
      stub_refresh(200, token_response())

      assert {:ok, @new_access} = AccessToken.fetch()
      assert_received {:refresh_request, _request}
    end
  end

  describe "refused or ambiguous refresh" do
    test "a refused refresh marks the row, keeps the old pair and never resends it" do
      {:ok, _row} = save(@expired)
      before = row()
      stub_refresh(400, %{"error" => "invalid_grant"})

      assert {:error, :reconnect_required} = AccessToken.fetch()
      assert_received {:refresh_request, _request}
      refute_received {:refresh_request, _request}

      marked = row()
      assert marked.reconnect_required
      assert marked.encrypted_tokens == before.encrypted_tokens

      assert {:error, :reconnect_required} = AccessToken.fetch()
      refute_received {:refresh_request, _request}
    end

    test "ambiguous or malformed rotations mark the row once without retrying" do
      responses = [
        {"timeout", &Req.Test.transport_error(&1, :timeout)},
        {"server error", &send_json(&1, 500, %{})},
        {"redirect",
         fn plug_conn ->
           plug_conn
           |> Plug.Conn.put_resp_header("location", "https://elsewhere.invalid/oauth/token")
           |> Plug.Conn.send_resp(:found, "")
         end},
        {"not json", &Plug.Conn.send_resp(&1, :ok, "not json")},
        {"no rotated refresh token", &send_json(&1, 200, Map.delete(token_response(), "refresh_token"))},
        {"no confirmed scope", &send_json(&1, 200, Map.delete(token_response(), "scope"))}
      ]

      for {label, respond} <- responses do
        {:ok, _row} = save(@expired)
        stub_refresh(respond)

        assert AccessToken.fetch() == {:error, :reconnect_required}, label
        assert_received {:refresh_request, _request}
        refute_received {:refresh_request, _request}
        assert row().reconnect_required, label
      end
    end

    test "a failed save leaves the row marked and the old refresh token is never resent" do
      {:ok, _row} = save(@expired)

      stub_refresh(fn plug_conn ->
        # Without the vault the save cannot encrypt the rotated pair.
        :ok = Supervisor.terminate_child(SoundShelf.Supervisor, Vault)
        send_json(plug_conn, 200, token_response())
      end)

      assert_raise Ash.Error.Unknown, fn -> AccessToken.fetch() end
      assert_received {:refresh_request, _request}
      assert row().reconnect_required

      {:ok, _pid} = Supervisor.restart_child(SoundShelf.Supervisor, Vault)

      assert AccessToken.fetch() == {:error, :reconnect_required}
      refute_received {:refresh_request, _request}
    end
  end

  describe "no usable connection" do
    test "no stored row is reconnect-required" do
      assert AccessToken.fetch() == {:error, :reconnect_required}
    end

    test "a marked row never refreshes, even when the access token is unexpired" do
      {:ok, connection} = save(@unexpired)
      {:ok, _marked} = Yoto.require_reconnection(connection)
      stub_refresh(200, token_response())

      assert AccessToken.fetch() == {:error, :reconnect_required}
      refute_received {:refresh_request, _request}
    end

    test "missing configuration is unavailable and does not mark the row" do
      {:ok, _row} = save(@expired)
      Application.delete_env(:sound_shelf, Credentials)

      assert AccessToken.fetch() == {:error, :unavailable}
      refute row().reconnect_required
    end
  end

  describe "reconnect" do
    test "reconnecting replaces the pair and clears the mark without any refresh" do
      {:ok, connection} = save(@expired)
      {:ok, _marked} = Yoto.require_reconnection(connection)

      # The same action the callback uses, with no queue or delivery check.
      {:ok, _row} =
        save(@unexpired, %{
          access_token: "reconnect-access-canary",
          refresh_token: "reconnect-refresh-canary"
        })

      stub_refresh(200, token_response())

      assert {:ok, "reconnect-access-canary"} = AccessToken.fetch()
      refute_received {:refresh_request, _request}
      refute row().reconnect_required
    end
  end

  describe "privacy" do
    test "a failed refresh logs its bounded reason without tokens or response bodies" do
      {:ok, _row} = save(@expired)

      stub_refresh(400, %{
        "error" => "invalid_grant",
        "error_description" => "refresh-response-body-canary-x9z"
      })

      log =
        capture_log(fn ->
          assert {:error, :reconnect_required} = AccessToken.fetch()
        end)

      assert log =~ "event=yoto_refresh_failed"
      assert log =~ "reason=upstream_rejected"

      for canary <- [
            "old-access-canary",
            "old-refresh-canary",
            "refresh-response-body-canary-x9z",
            "login.yotoplay.com"
          ] do
        refute log =~ canary
      end

      {:ok, _row} = save(@expired)
      stub_refresh(&Req.Test.transport_error(&1, :timeout))

      log =
        capture_log(fn ->
          assert {:error, :reconnect_required} = AccessToken.fetch()
        end)

      assert log =~ "event=yoto_refresh_failed"
      assert log =~ "reason=request_failed"
      refute log =~ "old-refresh-canary"
    end

    test "a refresh never logs plaintext token material" do
      {:ok, _row} = save(@expired)
      stub_refresh(200, token_response())

      log =
        capture_debug_log(fn ->
          assert {:ok, @new_access} = AccessToken.fetch()
        end)

      # Debug SQL was captured; the ciphertext envelope may appear, plaintext never.
      assert log =~ "yoto_connection"

      for canary <- ["old-access-canary", "old-refresh-canary", @new_access, @new_refresh] do
        refute log =~ canary
      end
    end
  end

  defp save(expires_at, pair \\ @old_pair) do
    Yoto.save_connection(%{tokens: pair, expires_at: expires_at, scopes: @scopes})
  end

  defp row, do: Ash.read_one!(Connection)

  # Observations are sent to the test process: an assert inside the plug could be
  # turned into a transport error and hide the failure.
  defp stub_refresh(respond) when is_function(respond, 1) do
    test = self()

    Req.Test.stub(self(), fn plug_conn ->
      {:ok, body, plug_conn} = Plug.Conn.read_body(plug_conn)

      send(
        test,
        {:refresh_request,
         %{
           method: plug_conn.method,
           host: plug_conn.host,
           path: plug_conn.request_path,
           form: URI.decode_query(body),
           in_transaction?: Repo.in_transaction?(),
           marked?: row().reconnect_required
         }}
      )

      respond.(plug_conn)
    end)
  end

  defp stub_refresh(status, body) when is_integer(status) do
    stub_refresh(&send_json(&1, status, body))
  end

  defp send_json(plug_conn, status, body) do
    plug_conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp token_response do
    %{
      "access_token" => @new_access,
      "refresh_token" => @new_refresh,
      "token_type" => "Bearer",
      "expires_in" => 3600,
      "scope" => "user:content:manage user:content:view offline_access"
    }
  end

  # `capture_log` never overrides `Logger.level/0`, and test.exs pins the
  # primary level to :warning — debug events must be let through for the
  # duration of the capture so the emitted lines are the real output.
  defp capture_debug_log(fun) do
    level = Logger.level()
    Logger.configure(level: :debug)

    try do
      capture_log([level: :debug], fun)
    after
      Logger.configure(level: level)
    end
  end
end
