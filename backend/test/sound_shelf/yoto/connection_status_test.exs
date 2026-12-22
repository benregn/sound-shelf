defmodule SoundShelf.Yoto.ConnectionStatusTest do
  @moduledoc """
  The stored-metadata status read: nil, or the singleton row with its id
  and persisted reconnect flag selected — never a decryption, readiness
  or usability verdict, and never a mutation of the row.
  """
  use SoundShelf.DataCase, async: false

  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Vault

  setup :install_synthetic_vault

  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "user:content:view", "offline_access"]
  @expires ~U[2030-01-01 00:00:00Z]

  defp save(pair \\ @pair, scopes \\ @scopes, expires \\ @expires) do
    Connection
    |> Ash.Changeset.for_create(
      :save_connection,
      %{expires_at: expires, scopes: scopes, tokens: pair}
    )
    |> Ash.create()
  end

  test "the lifecycle walks nil -> unmarked record -> marked -> unmarked" do
    assert {:ok, nil} = Yoto.connection_status()

    assert {:ok, first} = save()

    assert {:ok, %Connection{id: id, reconnect_required: false}} = Yoto.connection_status()
    assert id == first.id

    assert {:ok, _marked} = Yoto.require_reconnection(first)

    assert {:ok, %Connection{reconnect_required: true}} = Yoto.connection_status()
    assert {:ok, %Connection{reconnect_required: true}} = Yoto.connection_status()

    assert {:ok, _saved} = save()
    assert {:ok, %Connection{reconnect_required: false}} = Yoto.connection_status()
  end

  test "an expired access token alone returns the unmarked record" do
    assert {:ok, _saved} = save(@pair, @scopes, ~U[2020-01-01 00:00:00Z])
    assert {:ok, %Connection{reconnect_required: false}} = Yoto.connection_status()
  end

  test "the read selects only id and the flag and never mutates the row" do
    assert {:ok, first} = save()
    before = Ash.read_one!(Connection)

    for _attempt <- 1..3 do
      assert {:ok, %Connection{} = record} = Yoto.connection_status()
      assert Ash.Resource.selected?(record, :id)
      assert Ash.Resource.selected?(record, :reconnect_required)
      refute Ash.Resource.selected?(record, :encrypted_tokens)
      assert %Ash.NotLoaded{} = record.tokens
    end

    unchanged = Ash.read_one!(Connection)
    assert unchanged.updated_at == before.updated_at
    assert unchanged.inserted_at == before.inserted_at
    assert unchanged.encrypted_tokens == before.encrypted_tokens
    assert unchanged.id == first.id
  end

  test "damaged stored credential data does not change the persisted flag" do
    assert {:ok, first} = save()

    # Corrupt the ciphertext and drop a required grant: the status read
    # selects only id and the flag, so it cannot decrypt and reclassifies
    # nothing — an unmarked row stays unmarked however unusable it is.
    forged =
      %{"not" => "a pair"}
      |> :erlang.term_to_binary()
      |> Vault.encrypt!()
      |> Base.encode64()

    Repo.query!(
      "UPDATE yoto_connection SET encrypted_tokens = $1, scopes = $2 WHERE id = $3",
      [forged, ["offline_access"], Ecto.UUID.dump!(first.id)]
    )

    assert {:ok, %Connection{} = record} = Yoto.connection_status()
    assert record.id == first.id
    refute record.reconnect_required
    refute Ash.Resource.selected?(record, :encrypted_tokens)
    assert %Ash.NotLoaded{} = record.tokens

    assert {:ok, _marked} = Connection |> Ash.read_one!() |> Yoto.require_reconnection()
    assert {:ok, %Connection{reconnect_required: true}} = Yoto.connection_status()

    unchanged = Ash.read_one!(Connection)
    assert unchanged.reconnect_required
    assert unchanged.encrypted_tokens == forged
    assert unchanged.scopes == ["offline_access"]
  end

  test "the read does not consult configuration or vault readiness" do
    assert {:ok, first} = save()

    key = SoundShelf.Yoto.Credentials
    original = Application.get_env(:sound_shelf, key)

    # The env mutation under test lives outside the checked-in call
    # pattern; this module runs sync and restores env on exit.
    on_exit(fn -> restore_env(key, original) end)

    # With no configuration the vault is inert; the status read performs
    # no readiness precheck and still returns the stored row.
    with_credentials(client_id: nil, redirect_uri: nil, token_key: nil)

    assert {:ok, %Connection{id: id, reconnect_required: false}} = Yoto.connection_status()
    assert id == first.id
  end

  defp with_credentials(values) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, SoundShelf.Yoto.Credentials, values)
  end

  defp restore_env(key, original) do
    # credo:disable-for-next-line Rbtz.CredoChecks.Warning.ApplicationPutEnvInTests
    Application.put_env(:sound_shelf, key, original)
  end
end
