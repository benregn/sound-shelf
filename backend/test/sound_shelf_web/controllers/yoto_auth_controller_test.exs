defmodule SoundShelfWeb.YotoAuthControllerTest do
  @moduledoc """
  The browser boundary of the OAuth flow, exercised through the real
  endpoint with real session handling.

  Every journey walks the browser path: the settings page renders the
  CSRF-protected Connect form, the POST submits its token with the session
  cookie, and the callback returns on that same signed cookie. The token
  exchange boundary is `Req.Test` with synthetic values only; canary
  markers prove that no secret reaches the browser, the flash, or the
  request logs.
  """
  use SoundShelfWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.TokenClient

  @connect_path "/settings/yoto/connect"
  @callback_path "/settings/yoto/callback"
  @settings_path "/settings/yoto"

  @access_marker "synthetic-access-canary"
  @refresh_marker "synthetic-refresh-canary"
  @code_marker "synthetic-code-canary"
  @description_marker "synthetic-provider-description-canary"
  @csrf_input_selector ~s|input[name="_csrf_token"]|
  @csrf_meta_selector ~s|meta[name="csrf-token"]|

  setup :install_synthetic_vault

  setup do
    Req.Test.verify_on_exit!()
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})
    :ok
  end

  describe "initiation" do
    test "GET cannot initiate the flow", %{conn: conn} do
      conn = get(conn, @connect_path)
      assert conn.status == 404
    end

    test "POST without a CSRF token is rejected by the real check", %{conn: conn} do
      # `build_conn` marks test connections to skip CSRF protection;
      # enabling the real check is the point of this test.
      conn = Plug.Conn.put_private(conn, :plug_skip_csrf_protection, false)
      assert_error_sent 403, fn -> post(conn, @connect_path) end
    end

    test "connect redirects to the provider with the authorization fields", %{conn: conn} do
      {conn, location} = browser_connect(conn)

      uri = URI.parse(location)
      assert uri.scheme == "https"
      assert uri.host == "login.yotoplay.com"
      assert uri.path == "/authorize"

      query = URI.decode_query(uri.query)
      assert query["response_type"] == "code"
      assert query["client_id"] == "synthetic-client-id"
      assert query["redirect_uri"] == "http://localhost:4000/settings/yoto/callback"
      assert query["audience"] == "https://api.yotoplay.com"
      assert query["scope"] == "user:content:manage offline_access"
      assert query["code_challenge_method"] == "S256"
      assert valid_token_shape?(query["state"])
      assert valid_token_shape?(query["code_challenge"])

      # The callback carries no data yet; only the opaque binding is in the
      # signed session cookie the browser holds.
      assert conn.resp_cookies["_sound_shelf_key"]

      # The redirect answer is the Location header and nothing else: an
      # HTML fallback copy of the authorization URL would be a second,
      # avoidable copy of the state in a rendered body.
      assert conn.resp_body == ""
      refute conn.resp_body =~ query["state"]

      :ok
    end

    test "connect values are independent randoms, never derived from the request", %{conn: conn} do
      {conn, first} = browser_connect(conn)
      {_conn, second} = browser_connect(conn)

      first_query = URI.decode_query(URI.parse(first).query)
      second_query = URI.decode_query(URI.parse(second).query)

      assert first_query["state"] != second_query["state"]
      assert first_query["code_challenge"] != second_query["code_challenge"]
    end

    test "connect with missing configuration is rejected before any redirect", %{conn: conn} do
      install_credentials(nil)

      assert_rejected_connect(conn)
    end

    test "connect with partial configuration is rejected", %{conn: conn} do
      install_credentials(client_id: "synthetic-client-id")

      assert_rejected_connect(conn)
    end

    test "connect with a mismatched callback path is rejected as invalid configuration", %{
      conn: conn
    } do
      install_credentials(
        client_id: "synthetic-client-id",
        redirect_uri: "http://localhost:4000/elsewhere/callback",
        token_key: token_key()
      )

      assert_rejected_connect(conn)
    end
  end

  describe "successful connection" do
    test "exchanges once, writes one encrypted row and redirects clean", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      assert_clean_redirect(conn)
      assert_security_headers(conn)
      assert_recycle_renders(conn, "Yoto connected.")

      # The form of the single exchange is exact: the configured client and
      # callback verbatim, the callback's code, and the server-side verifier
      # whose S256 hash is the challenge the authorization redirect carried.
      assert_received {:exchange, method, form}
      assert method == "POST"
      assert form["grant_type"] == "authorization_code"
      assert form["client_id"] == "synthetic-client-id"
      assert form["redirect_uri"] == "http://localhost:4000/settings/yoto/callback"
      assert form["code"] == @code_marker
      assert valid_token_shape?(form["code_verifier"])
      refute Map.has_key?(form, "client_secret")
      assert challenge(form["code_verifier"]) == query["code_challenge"]

      assert Repo.aggregate(Connection, :count) == 1

      row = Ash.read_one!(Connection)
      assert row.reconnect_required == false
      assert row.scopes == ["user:content:manage", "offline_access"]
      assert is_binary(row.encrypted_tokens)
      refute row.encrypted_tokens =~ @access_marker
      refute row.encrypted_tokens =~ @refresh_marker

      assert %Ash.NotLoaded{} = row.tokens

      assert Ash.load!(row, :tokens).tokens == %{
               access_token: @access_marker,
               refresh_token: @refresh_marker
             }

      remaining = DateTime.diff(row.expires_at, DateTime.utc_now(), :second)
      assert remaining > 3500 and remaining <= 3600
    end

    test "reconnect replaces the tuple atomically and clears the reconnect flag", %{conn: conn} do
      {conn, first_id} = connect_successfully(conn)

      {:ok, marked} = conn |> load_row(first_id) |> Yoto.require_reconnection()
      assert marked.reconnect_required

      replacement =
        valid_token_response(%{
          "access_token" => "synthetic-access-replacement",
          "refresh_token" => "synthetic-refresh-replacement"
        })

      {conn, query} = browser_extract(conn)
      stub_token_exchange(replacement)
      callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      assert Repo.aggregate(Connection, :count) == 1
      row = Ash.read_one!(Connection)
      assert row.id == first_id
      refute row.reconnect_required

      assert Ash.load!(row, :tokens).tokens == %{
               access_token: "synthetic-access-replacement",
               refresh_token: "synthetic-refresh-replacement"
             }
    end
  end

  describe "state matching" do
    test "a callback without any session exchanges nothing", %{conn: conn} do
      stub_token_exchange(valid_token_response())

      conn = get(conn, callback_query(%{"code" => @code_marker, "state" => "whatever"}))

      assert_clean_redirect(conn)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "a mismatched state neither exchanges nor consumes the attempt", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      mismatched = callback(conn, %{"code" => @code_marker, "state" => "forged-state"})
      assert_clean_redirect(mismatched)
      refute_received {:exchange, _method, _form}

      # The legitimate callback still completes: the forged one did not
      # destroy the in-flight attempt.
      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})
      assert_recycle_renders(conn, "Yoto connected.")
      assert_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 1
    end

    test "another session's state never matches this session's attempt", %{conn: conn} do
      {first_conn, first_query} = browser_extract(conn)
      {second_conn, second_query} = browser_extract(conn)

      stub_token_exchange(valid_token_response())

      # The second session's callback carrying the first session's state
      # fails and leaves both attempts intact.
      crossed = callback(second_conn, %{"code" => @code_marker, "state" => first_query["state"]})
      assert_clean_redirect(crossed)
      refute_received {:exchange, _method, _form}

      first_done =
        callback(first_conn, %{"code" => @code_marker, "state" => first_query["state"]})

      assert_received {:exchange, _method, _form}
      assert_clean_redirect(first_done)

      # The first session consumed the one row; the second session's own
      # state still matches its own attempt, and its callback is handled on
      # its own merits — it exchanges and replaces the tuple.
      second_done =
        callback(second_conn, %{"code" => @code_marker, "state" => second_query["state"]})

      assert_received {:exchange, _method, _form}
      assert_clean_redirect(second_done)
      assert Repo.aggregate(Connection, :count) == 1
    end

    test "an expired attempt never exchanges", %{conn: conn} do
      expire_attempts_immediately()
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      assert_clean_redirect(conn)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "a replayed callback never exchanges twice", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      params = %{"code" => @code_marker, "state" => query["state"]}
      first = callback(conn, params)
      assert_recycle_renders(first, "Yoto connected.")
      assert_received {:exchange, _method, _form}

      replayed = callback(conn, params)
      assert_clean_redirect(replayed)
      refute_recycle_renders(replayed, "Yoto connected.")
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 1
    end

    test "a concurrent duplicate callback exchanges exactly once", %{conn: conn} do
      {conn, query} = browser_extract(conn)

      # The racers run outside the test process, where the `Req.Test`
      # ownership of the test process does not reach; a plain function plug
      # answers the winner's exchange instead. The atomic take is the point
      # of the test, not the stub mechanics.
      parent = self()

      plug = fn plug_conn ->
        {:ok, body, plug_conn} = Plug.Conn.read_body(plug_conn)
        send(parent, {:exchange, plug_conn.method, URI.decode_query(body)})

        plug_conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(:ok, Jason.encode!(valid_token_response()))
      end

      params = %{"code" => @code_marker, "state" => query["state"]}

      racers =
        for _racer <- 1..2 do
          spawn(fn ->
            receive do
              :go ->
                Process.put({TokenClient, :req_test_options}, plug: plug)

                result =
                  conn
                  |> carry_cookies()
                  |> get(callback_query(params))

                send(
                  parent,
                  {:racer_done, self(), result |> carry_cookies() |> get(@settings_path)}
                )
            end
          end)
        end

      Enum.each(racers, &Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), &1))
      Enum.each(racers, &send(&1, :go))

      bodies =
        for racer <- racers do
          assert_receive {:racer_done, ^racer, conn}, 5_000
          conn.resp_body
        end

      successes = Enum.count(bodies, &(&1 =~ "Yoto connected."))
      assert successes == 1
      assert_received {:exchange, _method, _form}
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 1
    end
  end

  describe "terminal denial and malformed callbacks" do
    test "denial exchanges nothing, stores nothing and gives safe feedback", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      conn =
        callback(conn, %{
          "error" => "access_denied",
          "error_description" => @description_marker,
          "error_uri" => "https://provider.invalid/" <> @description_marker,
          "state" => query["state"]
        })

      assert_clean_redirect(conn)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0

      body = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
      assert body =~ "Yoto connection was not approved; nothing was connected."
      refute body =~ @description_marker
    end

    test "denial consumes the attempt: a later code with the same state fails", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      callback(conn, %{"error" => "access_denied", "state" => query["state"]})

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})
      assert_clean_redirect(conn)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "a provider error other than denial is a plain failure", %{conn: conn} do
      {conn, query} = browser_extract(conn)

      conn =
        callback(conn, %{
          "error" => "server_error",
          "error_description" => @description_marker,
          "state" => query["state"]
        })

      assert_clean_redirect(conn)

      body = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
      assert body =~ "Yoto connection failed. No connection was stored."
      refute body =~ "not approved"
      refute body =~ @description_marker
    end

    test "a matched callback with neither code nor error is terminal and exchanges nothing", %{
      conn: conn
    } do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      first = callback(conn, %{"state" => query["state"]})
      assert_clean_redirect(first)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0

      # Consumed: even the correct code cannot revive the attempt. The replay
      # carries the original pre-callback cookie, so the refusal is the
      # server-side consumption, not the session's deleted binding.
      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})
      refute_received {:exchange, _method, _form}
      assert_clean_redirect(conn)
    end

    test "an error alongside a code never exchanges", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      conn =
        callback(conn, %{
          "error" => "access_denied",
          "code" => @code_marker,
          "state" => query["state"]
        })

      assert_clean_redirect(conn)
      refute_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "a non-scalar error key never exchanges, even alongside a code", %{conn: conn} do
      # The malformed shapes are the query parser's list and map decoding:
      # `error[]=access_denied` and `error[reason]=access_denied`.
      for malformed_error <- ["error[]=access_denied", "error[reason]=access_denied", "error[]="] do
        {conn, query} = browser_extract(carry_cookies(conn))
        stub_token_exchange(valid_token_response())

        path =
          @callback_path <>
            "?" <>
            URI.encode_query(%{"code" => @code_marker, "state" => query["state"]}) <>
            "&" <> malformed_error

        first = conn |> carry_cookies() |> get(path)

        assert_clean_redirect(first)
        refute_received {:exchange, _method, _form}
        assert Repo.aggregate(Connection, :count) == 0

        # Terminal: the attempt was consumed before the outcome branched. The
        # replay carries the original pre-callback cookie — the first answer
        # deleted the binding from the session, so only server-side
        # consumption can explain the refusal.
        conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})
        refute_received {:exchange, _method, _form}
        assert_clean_redirect(conn)
      end
    end
  end

  describe "upstream and response validation" do
    test "syntactically valid additional grants are confirmed and stored", %{conn: conn} do
      {conn, query} = browser_extract(conn)

      stub_token_exchange(%{
        "access_token" => @access_marker,
        "refresh_token" => @refresh_marker,
        "token_type" => "Bearer",
        "expires_in" => 3600,
        "scope" => "user:content:manage offline_access extra:scope_1"
      })

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})
      assert_recycle_renders(conn, "Yoto connected.")

      row = Ash.read_one!(Connection)
      assert "extra:scope_1" in row.scopes
      assert "user:content:manage" in row.scopes
      assert "offline_access" in row.scopes
    end

    test "a provider rejection or error fails the connection without a row", %{conn: conn} do
      for status <- [400, 401, 500, 502] do
        {conn, query} = browser_extract(carry_cookies(conn))
        stub_token_exchange(&Plug.Conn.send_resp(&1, status, "{}"))

        conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

        assert_clean_redirect(conn)
        assert_received {:exchange, _method, _form}
        assert Repo.aggregate(Connection, :count) == 0
      end
    end

    test "a transport timeout fails the connection without a row", %{conn: conn} do
      {conn, query} = browser_extract(conn)

      stub_token_exchange(&Req.Test.transport_error(&1, :timeout))

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      assert_clean_redirect(conn)
      assert_received {:exchange, _method, _form}
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "invalid token fields fail closed", %{conn: conn} do
      invalid_bodies = [
        {"missing refresh",
         %{
           "access_token" => @access_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage offline_access"
         }},
        {"empty access",
         %{
           "access_token" => "",
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage offline_access"
         }},
        {"whitespace access",
         %{
           "access_token" => "has space",
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage offline_access"
         }},
        {"basic type",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Basic",
           "expires_in" => 3600,
           "scope" => "user:content:manage offline_access"
         }},
        {"zero expiry",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 0,
           "scope" => "user:content:manage offline_access"
         }},
        {"negative expiry",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => -5,
           "scope" => "user:content:manage offline_access"
         }},
        {"float expiry",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600.5,
           "scope" => "user:content:manage offline_access"
         }},
        {"absurd expiry",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 31_536_001,
           "scope" => "user:content:manage offline_access"
         }},
        {"string expiry",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => "3600",
           "scope" => "user:content:manage offline_access"
         }},
        {"absent scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600
         }},
        {"insufficient scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage"
         }},
        {"tab-separated scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage\toffline_access"
         }},
        {"newline-separated scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage\noffline_access"
         }},
        {"double-spaced scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => "user:content:manage  offline_access"
         }},
        {"space-padded scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => " user:content:manage offline_access"
         }},
        {"quoted-token scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => ~s|user:content:manage "offline_access"|
         }},
        {"empty scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => ""
         }},
        {"malformed scope",
         %{
           "access_token" => @access_marker,
           "refresh_token" => @refresh_marker,
           "token_type" => "Bearer",
           "expires_in" => 3600,
           "scope" => ["user:content:manage", "offline_access"]
         }}
      ]

      for {name, body} <- invalid_bodies do
        {conn, query} = browser_extract(carry_cookies(conn))
        stub_token_exchange(200, body)

        conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

        assert_received {:exchange, _method, _form}
        assert_clean_redirect(conn)

        failure_page = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)

        assert failure_page =~ "Yoto connection failed",
               "expected #{name} to fail the connection"

        refute failure_page =~ @access_marker
        refute failure_page =~ @refresh_marker
        assert Repo.aggregate(Connection, :count) == 0, "expected #{name} to store no row"
      end
    end

    test "malformed and non-object token responses fail closed", %{conn: conn} do
      for body <- ["not json at all", "[1,2,3]", "null", "", ~s|{"access_token":|] do
        {conn, query} = browser_extract(carry_cookies(conn))

        stub_token_exchange(fn conn ->
          conn
          |> Plug.Conn.put_resp_content_type("application/json")
          |> Plug.Conn.send_resp(:ok, body)
        end)

        conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

        assert_received {:exchange, _method, _form}
        assert_clean_redirect(conn)
        assert Repo.aggregate(Connection, :count) == 0
      end
    end

    # A bounded save error is not reachable through this controller: the
    # exchange validates every field the save validates, the vault gate
    # refuses the one predictable encryption failure, and AshCloak encrypts
    # with the raising variant inside the transaction — an infrastructure
    # failure crashes the request rather than returning a tuple, per the
    # project's error-handling rules. What this test proves is the vault
    # gate's pre-save failure: bounded feedback, consumed attempt, and the
    # stored tuple byte-for-byte intact. Transactional rollback of a real
    # save failure is covered at the resource level in the Yoto domain tests.
    test "a vault-gate refusal before the save leaves the previous tuple and flag untouched",
         %{conn: conn} do
      {conn, first_id} = connect_successfully(conn)

      {:ok, marked} = conn |> load_row(first_id) |> Yoto.require_reconnection()
      assert marked.reconnect_required
      before = Ash.read_one!(Connection)

      # The configuration changes mid-flight: the running vault still holds
      # the startup key material, its gate refuses the mismatching
      # configuration, and the save fails without touching the stored tuple.
      install_credentials(
        client_id: "synthetic-client-id-changed",
        redirect_uri: "http://localhost:4000/settings/yoto/callback",
        token_key: token_key()
      )

      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())
      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      # The exchange happens — the code is consumed either way — but the
      # vault gate refuses the save before any credential is touched, the
      # callback still redirects with the fixed failure feedback, and the
      # stored tuple is byte-for-byte what it was.
      assert_received {:exchange, _method, _form}
      assert_clean_redirect(conn)

      failure_page = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
      assert failure_page =~ "Yoto connection failed"

      unchanged = Ash.read_one!(Connection)
      assert unchanged.id == first_id
      assert unchanged.reconnect_required
      assert unchanged.encrypted_tokens == before.encrypted_tokens
      assert unchanged.expires_at == before.expires_at
      assert unchanged.scopes == before.scopes
    end
  end

  describe "privacy" do
    test "request-parameter filtering covers the OAuth fields in request logs", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      log =
        capture_debug_log(fn ->
          callback(conn, %{"code" => @code_marker, "state" => query["state"]})
        end)

      assert_received {:exchange, _method, form}
      refute log =~ @code_marker
      refute log =~ query["state"]
      refute log =~ form["code_verifier"]
      refute log =~ @access_marker
      refute log =~ @refresh_marker
      assert log =~ "[FILTERED]"
    end

    test "the callback redirect and the settings page carry no secret material", %{conn: conn} do
      {conn, query} = browser_extract(conn)
      stub_token_exchange(valid_token_response())

      conn = callback(conn, %{"code" => @code_marker, "state" => query["state"]})

      location = redirected_to(conn, :found)
      refute location =~ @code_marker
      refute location =~ query["state"]
      refute location =~ "code"
      assert location == @settings_path

      body = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
      refute body =~ @code_marker
      refute body =~ query["state"]
      refute body =~ @access_marker
      refute body =~ @refresh_marker
      assert body =~ "Connected"
    end
  end

  # --- the browser journey helpers ---

  # The connect half of the journey: the settings page supplies the CSRF
  # token of the real form, the POST submits it with the session cookie,
  # and the answer is the authorization redirect. Returns the conn with
  # the fresh session cookie and the redirect location.
  defp browser_connect(conn) do
    conn = conn |> carry_cookies() |> get(@settings_path)
    token = csrf_token(conn.resp_body)

    conn =
      conn
      |> carry_cookies()
      |> post(@connect_path, %{"_csrf_token" => token})

    {conn, redirected_to(conn, :found)}
  end

  # The connect half with the authorization query decoded for the test.
  defp browser_extract(conn) do
    {conn, location} = browser_connect(conn)
    {conn, URI.decode_query(URI.parse(location).query)}
  end

  # A connect POST like the browser submits it, tokens and cookies real.
  defp post_with_csrf(conn) do
    conn = conn |> carry_cookies() |> get(@settings_path)

    case csrf_token(conn.resp_body) do
      nil ->
        conn |> carry_cookies() |> post(@connect_path)

      token ->
        conn
        |> carry_cookies()
        |> post(@connect_path, %{"_csrf_token" => token})
    end
  end

  # The form input is what the browser submits; where no form renders, the
  # root layout's meta tag still carries the session's token.
  defp csrf_token(html) do
    document = LazyHTML.from_document(html)

    input =
      document
      |> LazyHTML.query(@csrf_input_selector)
      |> LazyHTML.attribute("value")
      |> List.first()

    if input do
      input
    else
      document
      |> LazyHTML.query(@csrf_meta_selector)
      |> LazyHTML.attribute("content")
      |> List.first()
    end
  end

  defp callback(conn, params) do
    conn
    |> carry_cookies()
    |> get(callback_query(params))
  end

  defp callback_query(params) do
    @callback_path <> "?" <> URI.encode_query(params)
  end

  # The conn test cookie jar: response cookies carry forward exactly like
  # the browser jar does, nothing hand-crafted. `build_conn` skips CSRF
  # protection by default — this suite re-enables the real check on every
  # request, because the flow's own protection is part of what is proven.
  defp carry_cookies(conn) do
    build_conn()
    |> Plug.Conn.put_private(:plug_skip_csrf_protection, false)
    |> Plug.Test.recycle_cookies(conn)
  end

  # A full successful connection, returning the conn and the row id.
  defp connect_successfully(conn) do
    {conn, query} = browser_extract(conn)
    stub_token_exchange(valid_token_response())

    conn
    |> callback(%{"code" => @code_marker, "state" => query["state"]})
    |> assert_clean_redirect()

    assert_received {:exchange, _method, _form}
    row = Ash.read_one!(Connection)
    {conn, row.id}
  end

  defp load_row(_conn, id) do
    Ash.get!(Connection, id)
  end

  # The token endpoint stub: one controlled JSON answer, or a raw function
  # for the failure shapes. Every stub reports the decoded exchange form.
  defp stub_token_exchange(body) when is_map(body) do
    stub_token_exchange(200, body)
  end

  defp stub_token_exchange(fun) when is_function(fun, 1) do
    test = self()

    Req.Test.stub(self(), fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:exchange, conn.method, URI.decode_query(body)})
      fun.(conn)
    end)
  end

  defp stub_token_exchange(status, body) when is_integer(status) do
    stub_token_exchange(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(body))
    end)
  end

  defp valid_token_response(overrides \\ %{}) do
    Map.merge(
      %{
        "access_token" => @access_marker,
        "refresh_token" => @refresh_marker,
        "token_type" => "Bearer",
        "expires_in" => 3600,
        "scope" => "user:content:manage offline_access"
      },
      overrides
    )
  end

  # --- assertions ---

  defp assert_clean_redirect(conn) do
    assert redirected_to(conn, :found) == @settings_path
    conn
  end

  defp assert_security_headers(conn) do
    assert ["no-store"] = get_resp_header(conn, "cache-control")
    assert ["no-referrer"] = get_resp_header(conn, "referrer-policy")
    conn
  end

  defp assert_recycle_renders(conn, text) do
    body = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
    assert body =~ text
    conn
  end

  defp refute_recycle_renders(conn, text) do
    body = conn |> carry_cookies() |> get(@settings_path) |> Map.fetch!(:resp_body)
    refute body =~ text
    conn
  end

  defp valid_token_shape?(token) when is_binary(token) do
    byte_size(token) == 43 and Regex.match?(~r/\A[A-Za-z0-9_-]+\z/, token)
  end

  defp challenge(verifier) do
    :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
  end

  defp token_key do
    <<170>> |> :binary.copy(32) |> Base.encode64()
  end

  # Deterministic expiry control: attempts written after this configuration
  # are already expired when they are taken, no sleeping involved.
  defp expire_attempts_immediately do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, OAuthAttempts, ttl_seconds: 0)

    on_exit(fn ->
      # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
      Application.delete_env(:sound_shelf, OAuthAttempts)
    end)
  end

  # Installs replacement credentials configuration for a test. The vault
  # fixture's own on-exit restore runs afterwards, so the exact previous
  # environment always returns.
  defp install_credentials(config) do
    if config do
      # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
      Application.put_env(:sound_shelf, Credentials, config)
    else
      Application.delete_env(:sound_shelf, Credentials)
    end

    :ok
  end

  # The attempt store is one supervised process shared across the suite,
  # so rejection is proven by absence of change rather than emptiness.
  defp assert_rejected_connect(conn) do
    before = :sys.get_state(OAuthAttempts)
    conn = post_with_csrf(conn)
    assert redirected_to(conn, :found) == @settings_path
    assert :sys.get_state(OAuthAttempts) == before
    conn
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
