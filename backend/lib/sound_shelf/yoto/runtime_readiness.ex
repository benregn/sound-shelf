defmodule SoundShelf.Yoto.RuntimeReadiness do
  @moduledoc """
  Metadata-only readiness of the Yoto runtime configuration and credential
  vault.

  The check never fetches or decrypts a credential and never calls the
  provider; it only answers whether the local runtime is configured well
  enough for a trusted caller to consider a Yoto operation.
  """

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.Vault

  @doc """
  The metadata-only connection readiness of the deployment.

  `:not_connected` and `:reconnect_required` are stored connection states;
  `:unavailable` means local configuration, vault or status storage could not
  be read. No credential is fetched or decrypted and no provider call is made.
  """
  @spec connection() :: :ok | {:error, :not_connected | :reconnect_required | :unavailable}
  def connection do
    with :ok <- configuration_and_vault(),
         {:ok, connection} <- Yoto.connection_status() do
      cond do
        connection == nil -> {:error, :not_connected}
        connection.reconnect_required -> {:error, :reconnect_required}
        true -> :ok
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, _read_error} -> {:error, :unavailable}
    end
  end

  @doc "Whether configuration and the credential vault are usable."
  @spec configuration_and_vault() :: :ok | {:error, :unavailable}
  def configuration_and_vault do
    case configuration() do
      :ok -> vault()
      error -> error
    end
  end

  @doc """
  The metadata-only readiness for append reads.

  Beyond the plain connection readiness, the stored connection must carry
  the `user:content:view` grant: a connection stored before that scope was
  required can list the owned cards but cannot read their details, so it
  must be reconnected. No credential is fetched or decrypted and no
  provider call is made.
  """
  @spec append_readiness() :: :ok | {:error, :not_connected | :reconnect_required | :unavailable}
  def append_readiness do
    with :ok <- configuration_and_vault(),
         {:ok, connection} <- Yoto.connection_status() do
      cond do
        connection == nil -> {:error, :not_connected}
        connection.reconnect_required -> {:error, :reconnect_required}
        not view_granted?(connection) -> {:error, :reconnect_required}
        true -> :ok
      end
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      {:error, _read_error} -> {:error, :unavailable}
    end
  end

  defp view_granted?(connection) do
    scopes = Map.get(connection, :scopes) || []
    "user:content:view" in scopes
  end

  defp configuration do
    case Credentials.configuration() do
      {:ok, _configuration} -> :ok
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp vault do
    case Vault.status() do
      :ready -> :ok
      :unavailable -> {:error, :unavailable}
    end
  end
end
