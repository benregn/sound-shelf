defmodule SoundShelfWeb.YotoLive.SettingsTest do
  use SoundShelfWeb.ConnCase, async: false

  import PhoenixTest
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto.Connection

  setup :install_synthetic_vault

  test "configured connection without a stored record is disconnected and offers Connect", %{
    conn: conn
  } do
    session = conn |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint) |> visit("/settings/yoto")

    session
    |> assert_has("h1", text: "Yoto settings")
    |> assert_has("[role='status']", text: "Yoto is disconnected.")
    |> assert_has("form[action='/settings/yoto/connect'][method='post'] button",
      text: "Connect Yoto"
    )
  end

  test "persisted connected metadata is displayed", %{conn: conn} do
    assert {:ok, _record} = save_connection()

    conn
    |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
    |> visit("/settings/yoto")
    |> assert_has("[role='status']", text: "Yoto is connected.")
  end

  test "persisted reconnect-required metadata changes the action label", %{conn: conn} do
    assert {:ok, record} = save_connection()
    assert {:ok, _marked} = SoundShelf.Yoto.require_reconnection(record)

    conn
    |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
    |> visit("/settings/yoto")
    |> assert_has("[role='status']", text: "Yoto needs to be reconnected.")
    |> assert_has("form[action='/settings/yoto/connect'][method='post'] button",
      text: "Reconnect Yoto"
    )
  end

  defp save_connection do
    Connection
    |> Ash.Changeset.for_create(:save_connection, %{
      tokens: %{access_token: "synthetic-access", refresh_token: "synthetic-refresh"},
      expires_at: ~U[2030-01-01 00:00:00Z],
      scopes: ["offline_access", "user:content:manage"]
    })
    |> Ash.create()
  end
end
