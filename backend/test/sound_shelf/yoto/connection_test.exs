defmodule SoundShelf.Yoto.ConnectionTest do
  @moduledoc """
  Persistence proofs for the one Yoto connection: the database-enforced
  singleton, whole-tuple atomic replacement and the reconnect flag.
  """
  use SoundShelf.DataCase, async: false

  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias Ash.Resource.Info
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection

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

  defp row, do: Ash.read_one!(Connection)

  describe "schema" do
    test "one encrypted pair column, no plaintext column" do
      names = Info.attribute_names(Connection)

      assert :encrypted_tokens in names
      refute :tokens in names
      refute :access_token in names
      refute :refresh_token in names
    end

    test "the encrypted column and the decrypt calc are private and sensitive" do
      attribute = Info.attribute(Connection, :encrypted_tokens)
      assert attribute.sensitive?
      refute attribute.public?

      calculation = Info.calculation(Connection, :tokens)
      assert calculation.sensitive?
      refute calculation.public?
    end

    test "the generated tokens argument is required and sensitive, with no per-token setters" do
      action = Info.action(Connection, :save_connection)
      argument = Enum.find(action.arguments, &(&1.name == :tokens))

      assert argument.sensitive?
      refute argument.allow_nil?
      refute Enum.any?(action.arguments, &(&1.name == :access_token))
      refute Enum.any?(action.arguments, &(&1.name == :refresh_token))
      refute :slot in action.accept
      refute :id in action.accept
    end

    test "raw SQL refuses a second slot, a nonconstant slot, and a null slot" do
      first_id = Ash.UUIDv7.generate()

      Repo.transaction(fn ->
        Repo.query!(
          "INSERT INTO yoto_connection (id, slot, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at) VALUES ($1, 1, $2, now(), '{}', false, now(), now())",
          [Ecto.UUID.dump!(first_id), "opaque"]
        )

        Repo.query!("SAVEPOINT second_slot")

        assert_raise Postgrex.Error, fn ->
          Repo.query!(
            "INSERT INTO yoto_connection (id, slot, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at) VALUES ($1, 1, $2, now(), '{}', false, now(), now())",
            [Ecto.UUID.dump!(Ash.UUIDv7.generate()), "opaque"]
          )
        end

        Repo.query!("ROLLBACK TO SAVEPOINT second_slot")

        assert_raise Postgrex.Error, fn ->
          Repo.query!(
            "INSERT INTO yoto_connection (id, slot, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at) VALUES ($1, 2, $2, now(), '{}', false, now(), now())",
            [Ecto.UUID.dump!(Ash.UUIDv7.generate()), "opaque"]
          )
        end

        Repo.query!("ROLLBACK TO SAVEPOINT second_slot")

        assert_raise Postgrex.Error, fn ->
          Repo.query!(
            "INSERT INTO yoto_connection (id, slot, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at) VALUES ($1, NULL, $2, now(), '{}', false, now(), now())",
            [Ecto.UUID.dump!(Ash.UUIDv7.generate()), "opaque"]
          )
        end
      end)
    end
  end

  describe "save_connection" do
    test "stores one opaque row the safe calc decrypts to the same pair" do
      assert {:ok, record} = save()

      assert record.id
      assert record.slot == 1
      assert is_binary(record.encrypted_tokens)
      refute inspect(record) =~ "synthetic"
      refute inspect(record) =~ "refresh"

      assert %Ash.NotLoaded{} = record.tokens

      stored =
        Repo.query!("SELECT encrypted_tokens FROM yoto_connection WHERE id = $1", [
          Ecto.UUID.dump!(record.id)
        ])

      [[ciphertext]] = stored.rows
      refute ciphertext =~ "synthetic"
      refute ciphertext =~ "refresh"

      loaded = Ash.load!(record, :tokens)
      assert loaded.tokens == @pair
    end

    test "replaces the whole tuple atomically and keeps the row id" do
      assert {:ok, first} = save()

      second_pair = %{
        access_token: "synthetic-access-second",
        refresh_token: "synthetic-refresh-second"
      }

      later = ~U[2031-06-01 12:00:00Z]

      assert {:ok, second} =
               save(
                 second_pair,
                 ["offline_access", "user:content:manage", "user:content:view"],
                 later
               )

      assert second.id == first.id
      assert second.expires_at == later
      assert second.scopes == ["offline_access", "user:content:manage", "user:content:view"]
      refute second.reconnect_required

      loaded = Ash.load!(row(), :tokens)
      assert loaded.tokens == second_pair
      assert Repo.aggregate(Connection, :count) == 1
    end

    test "a failed save leaves the previous tuple byte-for-byte and keeps the flag" do
      assert {:ok, first} = save()
      assert {:ok, _marked} = Yoto.require_reconnection(first)
      before = row()
      assert before.reconnect_required
      before_ciphertext = before.encrypted_tokens

      assert {:error, error} = save(%{access_token: "", refresh_token: "x"})
      refute inspect(error) =~ "synthetic"

      unchanged = row()
      assert unchanged.id == first.id
      assert unchanged.reconnect_required
      assert unchanged.encrypted_tokens == before_ciphertext

      loaded = Ash.load!(unchanged, :tokens)
      assert loaded.tokens == @pair
    end

    test "a failed first save leaves no row" do
      assert {:error, _error} = save(:not_a_pair)
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "a post-write failure rolls back the upsert and preserves the stored tuple" do
      assert {:ok, first} = save()
      before = row()

      # An after_action hook returning an error runs inside the action's
      # transaction, after the write — the ordinary supported way to fail a
      # save post-INSERT, so this exercises real rollback without a fault
      # fixture or schema manipulation.
      changeset =
        Connection
        |> Ash.Changeset.for_create(:save_connection, %{
          expires_at: ~U[2031-01-01 00:00:00Z],
          scopes: [
            "offline_access",
            "user:content:manage",
            "user:content:view",
            "user:profile:read"
          ],
          tokens: %{
            access_token: "synthetic-access-replacement",
            refresh_token: "synthetic-refresh-replacement"
          }
        })
        |> Ash.Changeset.after_action(fn _changeset, _record ->
          {:error, "forced post-write failure"}
        end)

      assert {:error, _error} = Ash.create(changeset)

      unchanged = row()
      assert unchanged.id == first.id
      assert unchanged.expires_at == before.expires_at
      assert unchanged.scopes == before.scopes
      assert unchanged.reconnect_required == before.reconnect_required
      assert unchanged.encrypted_tokens == before.encrypted_tokens
      assert Ash.load!(unchanged, :tokens).tokens == @pair
      assert Repo.aggregate(Connection, :count) == 1
    end

    test "rejects missing required grants and wrong shapes before any write" do
      assert {:error, _error} = save(@pair, ["offline_access"])
      assert {:error, _error} = save(@pair, [])
      assert {:error, _error} = save("scalar")
      assert Repo.aggregate(Connection, :count) == 0
    end

    test "stores valid scopes as given: order, duplicates and unknown grants preserved" do
      scopes = [
        "user:content:manage",
        "user:content:view",
        "provider:future:scope",
        "offline_access",
        "user:content:manage"
      ]

      assert {:ok, record} = save(@pair, scopes)
      assert record.scopes == scopes
      assert row().scopes == scopes
    end

    test "clears reconnect-required on a successful save" do
      assert {:ok, first} = save()
      assert {:ok, marked} = Yoto.require_reconnection(first)
      assert marked.reconnect_required

      assert {:ok, saved} = save(@pair)
      refute saved.reconnect_required
      refute row().reconnect_required
    end

    test "reconnect saves over unreadable ciphertext without decrypting it" do
      assert {:ok, first} = save()
      assert {:ok, _marked} = Yoto.require_reconnection(first)

      other_key_pair = %{
        access_token: "synthetic-access-new",
        refresh_token: "synthetic-refresh-new"
      }

      # Corrupt the stored ciphertext: a later save must not need to read the
      # old value.
      Repo.query!("UPDATE yoto_connection SET encrypted_tokens = $1 WHERE id = $2", [
        :crypto.strong_rand_bytes(64),
        Ecto.UUID.dump!(first.id)
      ])

      assert {:ok, saved} = save(other_key_pair)
      assert saved.id == first.id
      refute saved.reconnect_required

      loaded = Ash.load!(row(), :tokens)
      assert loaded.tokens == other_key_pair
    end
  end

  describe "require_reconnection" do
    test "marks the row idempotently without changing other fields" do
      assert {:ok, first} = save()
      before = row()

      assert {:ok, marked} = Yoto.require_reconnection(first)
      assert marked.reconnect_required
      assert marked.id == first.id
      assert marked.encrypted_tokens == before.encrypted_tokens
      assert marked.expires_at == before.expires_at
      assert marked.scopes == before.scopes

      marked_row = row()

      assert {:ok, again} = Yoto.require_reconnection(marked_row)
      assert again.reconnect_required
      assert again.updated_at == marked_row.updated_at
    end
  end
end
