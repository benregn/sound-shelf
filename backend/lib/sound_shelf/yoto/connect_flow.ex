defmodule SoundShelf.Yoto.ConnectFlow do
  @moduledoc """
  The authorization-code flow that connects one Yoto account, conn-free.

  The web layer owns sessions, CSRF, redirects and flash; this module owns
  everything the flow itself decides. A Connect begins with
  `begin/2`: the credentials configuration is validated — missing or
  invalid configuration, or a configured callback URI whose path is not
  the callback route the deployment actually serves, fails closed because
  the configured URI is sent verbatim in both OAuth requests and is never
  derived from request headers. A fresh begin discards the session's
  previous attempt, then generates independent random binding, state and
  PKCE verifier. Only the opaque binding leaves this module for the signed
  browser session; the state and verifier stay server-side in
  `SoundShelf.Yoto.OAuthAttempts`, keyed by that binding, for one
  short-lived attempt. The answer is the full provider authorization URL:
  the fixed endpoint, the configured client id and callback, the
  content-management and offline-access scopes, the state, and the S256
  challenge of the verifier.

  A callback completes through `complete/3`: the session binding and the
  returned state must both match an atomically taken attempt — once,
  before anything else happens, so a matched callback consumes its attempt
  even when it carries a denial or a malformed result, while a missing,
  expired, wrong-session or mismatched callback exchanges nothing and
  destroys nothing. Only then does the outcome branch: the presence of an
  `error` key is terminal in every shape — the exact scalar
  `access_denied` is a denial, anything else a failure — an accepted code
  is exchanged exactly once through `SoundShelf.Yoto.TokenClient`, and the
  validated pair is saved through the domain's own guarded action.

  The exchange re-validates the configuration at callback time, because it
  may have changed mid-flight. The vault readiness gate runs after the
  exchange and before the save: encryption is the first use of stored
  credentials, and a vault that can no longer encrypt fails the connection
  with the same bounded outcome instead of raising inside the save. The
  gate cannot close every race and does not have to: the row's
  transactional replacement keeps the previous tuple intact either way.

  Every outcome is one bounded atom. The web layer maps them to the fixed
  flash and redirect treatment; no callback query string, code, token,
  verifier or provider error description survives in here to be leaked.
  The result of the Ash save is internal: it is never inspected for
  details and never surfaced. A crashed save is a crashed request, per the
  project's error-handling rules.

  Token refresh is not here: the single `yoto` queue consumer owns refresh
  when delivery exists.
  """

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection.Validations.RequiredGrants
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.Provider
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.Vault

  @audience "https://api.yotoplay.com"

  @typedoc "The bounded result of one completed authorization attempt."
  @type outcome :: :connected | :denied | :failed

  @typedoc "The pieces of one started attempt the web layer needs."
  @type start :: %{binding: String.t(), url: String.t()}

  @doc """
  The validated credentials configuration of a deployment whose routes
  agree with it.

  The configured callback URI is used verbatim in both OAuth requests, so
  its path must be the callback route exactly — a mismatched path means
  the deployment's configuration disagrees with its routes and fails
  closed as invalid configuration. The settings page shares this check so
  a configuration the flow cannot use renders Unavailable rather than an
  action that always fails. The expected path is the caller's because the
  route is the web layer's fact; a compile-time verified `~p` path keeps
  the two sides consistent.
  """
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

  @doc """
  Begins one authorization attempt and answers what the browser needs.

  A fresh begin replaces the session's previous attempt: the old binding
  is dropped so one session never leaves two live attempts behind. The
  returned `url` is the complete provider authorization URL; the returned
  `binding` is the only value that may enter the browser session.
  """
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

  @doc """
  Completes one authorization attempt, whatever its outcome.

  `{:matched, outcome}` means the callback matched a live attempt and
  consumed it — the web layer drops the consumed binding from the session.
  `:no_match` means the callback matched nothing and destroyed nothing:
  a missing, expired, wrong-session or mismatched callback leaves a
  legitimate in-flight attempt untouched.
  """
  @spec complete(String.t(), String.t() | nil, map()) :: {:matched, outcome()} | :no_match
  def complete(callback_path, binding, params) when is_map(params) do
    with binding when is_binary(binding) <- binding,
         state when is_binary(state) <- params["state"],
         {:ok, verifier} <- OAuthAttempts.take(binding, state) do
      {:matched, settle(callback_path, params, verifier)}
    else
      _no_matching_attempt -> :no_match
    end
  end

  # The attempt is already consumed here: denial, provider errors and
  # malformed results are terminal and must never be replayable. The
  # presence of an `error` key is terminal in every shape — a denial
  # answer is the exact scalar only, and a list- or map-shaped error is
  # a malformed failure, never a code exchange.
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

  # One guarded save of the validated tuple. The result is internal: the
  # caller learns only success or failure, never the record or the error.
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
