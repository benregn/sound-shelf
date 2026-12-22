defmodule SoundShelf.Yoto.CredentialBoundaryTest do
  @moduledoc """
  Boundary proofs for the native AshCloak credential path against the real
  Connection resource: synthetic tampering, wrong-key and malformed payloads,
  invalid pairs, and no-public-secret cases.

  The pinned engine surfaces decrypt failures as `Ash.Error.Unknown` whose
  `errors` head is an `Ash.Error.Unknown.UnknownError` carrying the
  exception's formatted banner — `"** (ArgumentError) …"` from the
  AshCloak decode chain, `"** (SoundShelf.Yoto.CredentialError) …"` from
  the vault; the exception struct itself does not survive the wrap.
  Raised errors are checked for the canary that seeded them — upstream
  messages can inspect rejected values, so these assertions document what
  the boundary actually leaks rather than assuming it is silent.
  """
  use SoundShelf.DataCase, async: false

  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Vault

  setup :install_synthetic_vault

  @access "synthetic-access-canary"
  @refresh "synthetic-refresh-canary"
  @pair %{access_token: @access, refresh_token: @refresh}
  @scopes ["user:content:manage", "user:content:view", "offline_access"]

  defp save(pair \\ @pair) do
    Connection
    |> Ash.Changeset.for_create(:save_connection, %{
      expires_at: ~U[2030-01-01 00:00:00Z],
      scopes: @scopes,
      tokens: pair
    })
    |> Ash.create()
  end

  # Forges a stored envelope the way the encrypt path writes it: the decoded
  # term, Cloak-encrypted, then Base64 — so reads exercise authentication and
  # decode, not bare Base64 rejection.
  defp forge(term) do
    term |> :erlang.term_to_binary() |> Vault.encrypt!() |> Base.encode64()
  end

  defp row, do: Ash.read_one!(Connection)

  describe "guarded write" do
    test "a valid pair round-trips and never appears in inspected structures" do
      assert {:ok, record} = save()

      assert is_binary(record.encrypted_tokens)
      refute inspect(record) =~ "synthetic"
      assert %Ash.NotLoaded{} = record.tokens

      assert {:ok, loaded} = Ash.load(record, :tokens)
      assert loaded.tokens == @pair
      refute inspect(record) =~ "synthetic"
    end

    test "rejects malformed pairs and writes nothing" do
      for tokens <- [
            nil,
            "scalar-canary",
            42,
            %{},
            %{access_token: @access},
            %{refresh_token: @refresh},
            %{access_token: "", refresh_token: @refresh},
            %{access_token: @access, refresh_token: 123}
          ] do
        assert {:error, _error} = save(tokens)
      end

      assert Repo.aggregate(Connection, :count) == 0
    end

    test "accepted inputs normalize to the declared contract and preserve member bytes" do
      # The chosen native contract is a normalization boundary, not a strict
      # validator: string keys become the declared atoms, undeclared fields
      # are dropped, and the built-in string type accepts any binary —
      # `trim?: false` preserves the accepted bytes exactly.
      assert {:ok, _record} =
               save(%{"access_token" => @access, "refresh_token" => @refresh})

      assert Ash.load!(row(), :tokens).tokens == @pair

      assert {:ok, _record} =
               save(%{access_token: @access, refresh_token: @refresh, extra: "dropped"})

      assert Ash.load!(row(), :tokens).tokens == @pair

      opaque = %{access_token: <<255, 0, 32>>, refresh_token: @refresh}
      assert {:ok, _record} = save(opaque)
      assert Ash.load!(row(), :tokens).tokens == opaque
    end

    test "upstream: rejected argument values are echoed into the returned error" do
      # Characterizes a pinned-Ash limitation, not a SoundShelf guarantee:
      # InvalidArgument keeps the rejected `:tokens` map in `value`/`vars`
      # and `inspect` prints it, bypassing `sensitive?`. The only caller is
      # trusted server code that already holds the pair, so nothing crosses
      # a trust boundary — but raw error logging must never be added to the
      # save path. Asserted so the limitation cannot silently disappear.
      assert {:error, error} = save(%{access_token: @access, refresh_token: 123})
      assert inspect(error) =~ @access
    end
  end

  describe "guarded read" do
    test "tampered ciphertext raises the wrapped credential error, not plaintext" do
      {:ok, envelope} = @pair |> :erlang.term_to_binary() |> Vault.encrypt()
      <<first, rest::binary>> = envelope

      error =
        assert_raise Ash.Error.Unknown, fn ->
          tampered = Base.encode64(<<Bitwise.bxor(first, 1), rest::binary>>)
          Ash.load!(%Connection{encrypted_tokens: tampered}, :tokens)
        end

      assert [
               %Ash.Error.Unknown.UnknownError{
                 error: "** (SoundShelf.Yoto.CredentialError)" <> _rest
               }
               | _rest_errors
             ] = error.errors

      refute inspect(error) =~ "synthetic"
    end

    test "a foreign ciphertext raises the wrapped credential error, not plaintext" do
      # Valid Base64 around bytes this vault never wrote: the canonical
      # header check fails before authentication.
      foreign = :crypto.strong_rand_bytes(64)
      forged = %Connection{encrypted_tokens: Base.encode64(foreign)}

      error =
        assert_raise Ash.Error.Unknown, fn ->
          Ash.load!(forged, :tokens)
        end

      assert [
               %Ash.Error.Unknown.UnknownError{
                 error: "** (SoundShelf.Yoto.CredentialError)" <> _rest
               }
               | _rest_errors
             ] = error.errors

      refute inspect(error) =~ "synthetic"
    end

    test "malformed stored Base64 raises the wrapped decode error, not plaintext" do
      error =
        assert_raise Ash.Error.Unknown, fn ->
          Ash.load!(%Connection{encrypted_tokens: "not-valid-base64!!"}, :tokens)
        end

      assert [
               %Ash.Error.Unknown.UnknownError{error: "** (ArgumentError)" <> _rest}
               | _rest_errors
             ] = error.errors

      refute inspect(error) =~ "synthetic"
    end

    test "a decoded wrong-shape payload is returned raw and refused at the use boundary" do
      forged = %Connection{encrypted_tokens: forge(%{"not" => "a pair"})}

      # AshCloak returns untagged legacy terms without applying the map cast;
      # the trusted use boundary revalidates the decoded value against the
      # declared contract before trusting its content.
      assert {:ok, loaded} = Ash.load(forged, :tokens)
      assert loaded.tokens == %{"not" => "a pair"}

      %{constraints: constraints} = Ash.Resource.Info.calculation(Connection, :tokens)
      assert {:error, _error} = Ash.Type.apply_constraints(:map, loaded.tokens, constraints)
    end

    test "a rejected tagged payload raises an error checked for the canary" do
      # The `{:__ash_cloak__, _}` sentinel routes decoded terms through
      # cast_from_embedded; a member the string cast refuses produces an
      # ArgumentError whose message inspects the cast result. This test
      # records whether the rejected value itself is echoed — trusted
      # callers must not forward raw decrypt exceptions onward.
      canary = "canary-leak-check-#{System.unique_integer([:positive])}"

      forged = %Connection{
        encrypted_tokens: forge({:__ash_cloak__, %{access_token: %{"nested" => canary}, refresh_token: "x"}})
      }

      error =
        assert_raise Ash.Error.Unknown, fn ->
          Ash.load!(forged, :tokens)
        end

      assert [
               %Ash.Error.Unknown.UnknownError{error: "** (ArgumentError)" <> _rest}
               | _rest_errors
             ] = error.errors

      refute inspect(error) =~ canary
    end
  end
end
