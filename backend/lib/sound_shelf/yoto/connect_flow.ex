defmodule SoundShelf.Yoto.ConnectFlow do
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection.Validations.RequiredGrants
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.Provider
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.Vault

  @audience "https://api.yotoplay.com"

  @type outcome :: :connected | :denied | :failed

  @type start :: %{binding: String.t(), url: String.t()}

  @spec configuration(String.t()) :: {:ok, map()} | {:error, :invalid_configuration}
  def configuration(callback_path) when is_binary(callback_path) do
    with {:ok, config} <- Credentials.configuration(),
         {:ok, uri} <- URI.new(config.redirect_uri),
         true <- uri.path == callback_path do
      {:ok, config}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  @spec begin(String.t(), String.t() | nil) ::
          {:ok, start()} | {:error, :invalid_configuration}
  def begin(callback_path, previous_binding) do
    with {:ok, config} <- configuration(callback_path) do
      if is_binary(previous_binding), do: OAuthAttempts.drop(previous_binding)

      binding = random_token()
      state = random_token()
      verifier = random_token()

      :ok = OAuthAttempts.put(binding, state, verifier)

      query =
        URI.encode_query(%{
          "response_type" => "code",
          "client_id" => config.client_id,
          "redirect_uri" => config.redirect_uri,
          "audience" => @audience,
          "scope" => Enum.join(RequiredGrants.required(), " "),
          "state" => state,
          "code_challenge" => challenge(verifier),
          "code_challenge_method" => "S256"
        })

      {:ok, %{binding: binding, url: Provider.authorize_url() <> "?" <> query}}
    end
  end

  @spec complete(String.t(), String.t() | nil, map()) :: {:matched, outcome()} | :no_match
  def complete(callback_path, binding, params) when is_map(params) do
    with binding when is_binary(binding) <- binding,
         state when is_binary(state) <- params["state"],
         # Consume before classifying the result so denials and malformed callbacks cannot replay.
         {:ok, verifier} <- OAuthAttempts.take(binding, state) do
      {:matched, settle(callback_path, params, verifier)}
    else
      _no_matching_attempt -> :no_match
    end
  end

  defp settle(callback_path, params, verifier) do
    cond do
      Map.has_key?(params, "error") ->
        if params["error"] == "access_denied", do: :denied, else: :failed

      is_binary(params["code"]) and params["code"] != "" ->
        exchange(callback_path, params["code"], verifier)

      true ->
        :failed
    end
  end

  defp exchange(callback_path, code, verifier) do
    with {:ok, config} <- configuration(callback_path),
         {:ok, grant} <- TokenClient.exchange(code, verifier, config),
         :ready <- Vault.status(),
         {:ok, _connection} <- save(grant) do
      :connected
    else
      _failed -> :failed
    end
  end

  defp save(grant) do
    Yoto.save_connection(%{
      tokens: %{access_token: grant.access_token, refresh_token: grant.refresh_token},
      expires_at: grant.expires_at,
      scopes: grant.scopes
    })
  end

  defp random_token do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  defp challenge(verifier) do
    :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
  end
end
