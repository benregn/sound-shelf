defmodule SoundShelf.Yoto do
  use Ash.Domain

  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.TokenClient

  resources do
    resource SoundShelf.Yoto.Connection do
      define :save_connection, action: :save_connection
      define :require_reconnection, action: :require_reconnection
      define :connection_status, action: :connection_status, not_found_error?: false
    end
  end

  @oauth_ttl 600

  @doc "Returns the browser-facing connection state without exposing credentials."
  def settings_status do
    case Credentials.configuration() do
      {:error, _reason} ->
        :unavailable

      {:ok, _configuration} ->
        case connection_status() do
          {:ok, nil} -> :disconnected
          {:ok, %{reconnect_required: true}} -> :reconnect_required
          {:ok, _record} -> :connected
          {:error, _reason} -> :unavailable
        end
    end
  end

  @doc "Creates an OAuth authorization URL and retains its verifier server-side."
  def begin_authorization do
    with {:ok, config} <- Credentials.configuration() do
      state = random_url(32)
      verifier = random_url(48)

      challenge =
        verifier |> then(&:crypto.hash(:sha256, &1)) |> Base.url_encode64(padding: false)

      :ok = OAuthAttempts.put(state, verifier, System.system_time(:second) + @oauth_ttl)

      query =
        URI.encode_query(%{
          response_type: "code",
          client_id: config.client_id,
          redirect_uri: config.redirect_uri,
          audience: "https://api.yotoplay.com",
          scope: "user:content:manage offline_access",
          state: state,
          code_challenge: challenge,
          code_challenge_method: "S256"
        })

      {:ok, "https://login.yotoplay.com/authorize?#{query}", state}
    end
  end

  @doc "Consumes a session-validated callback state and saves a complete token pair."
  def complete_authorization(state, code) when is_binary(code) and byte_size(code) in 1..4096 do
    with {verifier, expiry} <- OAuthAttempts.take(state),
         true <- expiry >= System.system_time(:second),
         {:ok, config} <- Credentials.configuration(),
         {:ok, credentials} <- TokenClient.exchange(code, verifier, config),
         {:ok, _record} <- save_connection(credentials) do
      :ok
    else
      _failure -> {:error, :connection_failed}
    end
  end

  def complete_authorization(_state, _code), do: {:error, :connection_failed}

  defp random_url(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
end
