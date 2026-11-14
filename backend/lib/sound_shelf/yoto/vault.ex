defmodule SoundShelf.Yoto.Vault do
  @moduledoc """
  Dedicated supervised Cloak vault for trusted Yoto credential use.

  Missing/invalid Yoto configuration starts an inert vault, not a failing app.
  Configuration changes require a vault/application restart. The gate rejects
  stale cached configuration rather than encrypting with an old key.
  """
  use Cloak.Vault, otp_app: :sound_shelf

  alias SoundShelf.Yoto.CredentialError
  alias SoundShelf.Yoto.Credentials

  @tag "sound_shelf.yoto.v1"
  @header <<1, byte_size(@tag), @tag::binary>>

  @impl GenServer
  def init(_config) do
    case Credentials.configuration() do
      {:ok, credentials} ->
        {:ok,
         credentials: credentials,
         ciphers: [
           default: {Cloak.Ciphers.AES.GCM, tag: @tag, key: credentials.token_key, iv_length: 12}
         ]}

      {:error, _reason} ->
        {:ok, credentials: nil, ciphers: []}
    end
  end

  @impl GenServer
  def handle_call(:configuration_status, _from, config) do
    status =
      with {:ok, credentials} <- Credentials.configuration() do
        if credentials == config[:credentials], do: :ok, else: {:error, :encryption_unavailable}
      end

    {:reply, status, config}
  end

  def handle_call(message, from, config), do: super(message, from, config)

  @impl GenServer
  def format_status(status) do
    Map.new(status, fn
      {:state, _state} -> {:state, :redacted}
      {:log, _log} -> {:log, []}
      entry -> entry
    end)
  end

  @doc """
  Bounded readiness for callers that decide before touching credentials:
  `:ready` when the configuration is valid and the running vault still holds
  it, `:unavailable` otherwise (missing/invalid config, stale configuration
  after a restart, or a vault that is not running).
  """
  @spec status() :: :ready | :unavailable
  def status do
    case configured() do
      :ok -> :ready
      {:error, _reason} -> :unavailable
    end
  catch
    :exit, _reason -> :unavailable
  end

  @impl Cloak.Vault
  def encrypt(bytes), do: crypt(:encrypt, bytes, fn -> super(bytes) end)

  @impl Cloak.Vault
  def decrypt(bytes), do: crypt(:decrypt, bytes, fn -> super(bytes) end)

  @impl Cloak.Vault
  def encrypt(bytes, :default), do: encrypt(bytes)

  def encrypt(_bytes, _label) do
    with {:ok, _credentials} <- Credentials.configuration(), do: {:error, :invalid_credentials}
  end

  @impl Cloak.Vault
  def encrypt!(bytes), do: unwrap!(encrypt(bytes))

  @impl Cloak.Vault
  def encrypt!(bytes, label), do: unwrap!(encrypt(bytes, label))

  @impl Cloak.Vault
  def decrypt!(bytes), do: unwrap!(decrypt(bytes))

  defp crypt(operation, bytes, callback) do
    with :ok <- configured() do
      if valid_bytes?(operation, bytes) do
        normalize(callback.(), operation)
      else
        {:error, :invalid_credentials}
      end
    end
  catch
    :error, reason when reason in [:low_entropy, :notsup, :badarg] ->
      {:error, :encryption_unavailable}

    :error, {tag, _file, _description} when tag in [:badarg, :notsup, :error] ->
      {:error, :encryption_unavailable}

    :exit, {reason, _call} when reason in [:noproc, :timeout, :normal, :shutdown] ->
      {:error, :encryption_unavailable}
  end

  defp configured do
    # Preserve configuration-error precedence when down, without key-bearing RPCs.
    with {:ok, _credentials} <- Credentials.configuration() do
      GenServer.call(__MODULE__, :configuration_status)
    end
  end

  defp normalize({:ok, result}, _operation) when is_binary(result) and byte_size(result) > 0,
    do: {:ok, result}

  defp normalize(_result, operation), do: failure(operation)

  defp failure(:encrypt), do: {:error, :encryption_unavailable}
  defp failure(:decrypt), do: {:error, :invalid_credentials}

  # Cloak's tag decoder accepts noncanonical routing bytes and raises on short
  # inputs. Admit only this vault's canonical library header and full IV/tag.
  defp valid_bytes?(:decrypt, bytes) when is_binary(bytes) do
    byte_size(bytes) > byte_size(@header) + 12 + 16 and
      binary_part(bytes, 0, byte_size(@header)) == @header
  end

  defp valid_bytes?(:encrypt, bytes), do: is_binary(bytes) and byte_size(bytes) > 0

  defp valid_bytes?(_operation, _bytes), do: false

  defp unwrap!({:ok, bytes}), do: bytes
  defp unwrap!({:error, reason}), do: raise(CredentialError, reason: reason)
end
