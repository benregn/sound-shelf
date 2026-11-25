defmodule SoundShelfWeb.YotoLive.SettingsTest do
  @moduledoc """
  The settings page states and feedback, driven as a browser journey with
  PhoenixTest.

  The page is a stored-metadata read: the tests seed persistence through
  the domain's own actions and read the rendered states back. The external
  HTTP boundary of the OAuth flow is the controller suite's business; here
  the feedback cases only prove that the fixed flash outcomes of a callback
  redirect render in the page's ordinary flash treatment, and a revisit
  reads persisted status without any delivery or provider call.
  """
  use SoundShelfWeb.ConnCase, async: false

  import PhoenixTest
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Credentials

  setup :install_synthetic_vault

  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "offline_access"]
  @expires ~U[2030-01-01 00:00:00Z]

  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  describe "connection states" do
    test "valid configuration without a row shows Disconnected with the Connect action", %{
      conn: conn
    } do
      conn
      |> visit("/settings/yoto")
      |> assert_has("h1", "Yoto settings")
      |> assert_has(".badge", "Disconnected")
      |> assert_has("form[action='/settings/yoto/connect'][method='post']")
      |> assert_has("button[type='submit']", "Connect Yoto")
      |> assert_has("input[type='hidden'][name='_csrf_token']")
      |> refute_has("button", "Reconnect Yoto")
    end

    test "a flagged row shows Reconnect required with the Reconnect action", %{conn: conn} do
      {:ok, row} = save()
      {:ok, _marked} = Yoto.require_reconnection(row)

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Reconnect required")
      |> assert_has("button[type='submit']", "Reconnect Yoto")
      |> refute_has("button", "Connect Yoto")
    end

    test "an unflagged row shows Connected and no action", %{conn: conn} do
      {:ok, _row} = save()

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Connected")
      |> refute_has("form[action='/settings/yoto/connect']")
      |> refute_has("button", "Connect Yoto")
      |> refute_has("button", "Reconnect Yoto")
    end

    test "an expired access token alone still shows Connected", %{conn: conn} do
      {:ok, _row} = save(@pair, @scopes, ~U[2020-01-01 00:00:00Z])

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Connected")
      |> refute_has("button", "Reconnect Yoto")
    end

    test "missing configuration shows Unavailable and no action", %{conn: conn} do
      install_credentials(nil)

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Unavailable")
      |> refute_has("form[action='/settings/yoto/connect']")
      |> refute_has("button", "Connect Yoto")
    end

    test "invalid configuration shows Unavailable even with a stored row", %{conn: conn} do
      {:ok, _row} = save()
      install_credentials(client_id: "synthetic-client-id")

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Unavailable")
      |> refute_has("button", "Connect Yoto")
      |> refute_has("button", "Reconnect Yoto")
    end

    test "a callback path the routes do not serve is Unavailable, however valid otherwise", %{
      conn: conn
    } do
      install_credentials(
        client_id: "synthetic-client-id",
        redirect_uri: "http://localhost:4000/elsewhere/callback",
        token_key: token_key()
      )

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Unavailable")
      |> refute_has("form[action='/settings/yoto/connect']")
      |> refute_has("button", "Connect Yoto")
    end
  end

  describe "callback feedback" do
    test "success feedback renders in the ordinary flash treatment", %{conn: conn} do
      conn
      |> with_flash(:info, "Yoto connected.")
      |> visit("/settings/yoto")
      |> assert_has("#flash-info", "Yoto connected.")
    end

    test "denial feedback renders bounded and fixed", %{conn: conn} do
      conn
      |> with_flash(:info, "Yoto connection was not approved; nothing was connected.")
      |> visit("/settings/yoto")
      |> assert_has("#flash-info", "Yoto connection was not approved; nothing was connected.")
    end

    test "failure feedback renders bounded and fixed", %{conn: conn} do
      conn
      |> with_flash(:error, "Yoto connection failed. No connection was stored.")
      |> visit("/settings/yoto")
      |> assert_has("#flash-error", "Yoto connection failed. No connection was stored.")
    end
  end

  describe "revisiting" do
    test "a revisit reads the persisted status without any network or delivery", %{conn: conn} do
      {:ok, row} = save()

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Connected")
      |> reload_page()
      |> assert_has(".badge", "Connected")
      |> assert_path("/settings/yoto")

      {:ok, _marked} = Yoto.require_reconnection(row)

      conn
      |> visit("/settings/yoto")
      |> assert_has(".badge", "Reconnect required")
      |> reload_page()
      |> assert_has(".badge", "Reconnect required")
    end
  end

  defp save(pair \\ @pair, scopes \\ @scopes, expires \\ @expires) do
    Connection
    |> Ash.Changeset.for_create(
      :save_connection,
      %{expires_at: expires, scopes: scopes, tokens: pair}
    )
    |> Ash.create()
  end

  # Flash reaches the page exactly as the callback redirect carries it:
  # session data on the way in, never query parameters.
  defp with_flash(conn, kind, message) do
    conn
    |> Plug.Test.init_test_session(%{})
    |> Plug.Conn.put_session("phoenix_flash", %{to_string(kind) => message})
  end

  defp token_key do
    <<170>> |> :binary.copy(32) |> Base.encode64()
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
end
