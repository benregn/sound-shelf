defmodule SoundShelfWeb.YotoAuthController do
  @moduledoc """
  The browser boundary of the Yoto authorization-code flow.

  `POST /settings/yoto/connect` is the only way in: a GET cannot initiate,
  and the POST is CSRF-protected by the ordinary browser pipeline. Connect
  refuses to start when the credentials configuration is missing, invalid,
  or names a callback path other than this controller's callback route —
  the configured URI is sent verbatim in both OAuth requests and is never
  derived from request headers, so a deployment whose configuration does
  not match its routes fails closed rather than halfway.

  Each Connect generates an independent random session binding, state and
  PKCE verifier. Only the opaque binding enters the signed browser session;
  the state and verifier stay server-side in `SoundShelf.Yoto.OAuthAttempts`,
  keyed by that binding, for one short-lived attempt that a fresh Connect
  replaces. The browser is sent to the fixed provider authorization URL
  with the configured client id and callback, the content-management and
  offline-access scopes, and the S256 challenge of the verifier.

  `GET /settings/yoto/callback` first matches the session binding and the
  returned state and atomically takes the attempt — once, before anything
  else happens, so a matched callback consumes its attempt even when it
  carries a denial or a malformed result, while a missing, expired,
  wrong-session or mismatched callback exchanges nothing and destroys
  nothing. Only then does the outcome branch: a denial or provider error
  never exchanges, an accepted code is exchanged exactly once server-side,
  and the validated pair is saved through the domain's own guarded action.

  Every callback outcome is a redirect to the clean settings URL with a
  fixed flash message. No callback query string, code, token, verifier or
  provider error description reaches the flash, the session or the rendered
  page; the redirect carries no-store and no-referrer headers because the
  callback URL itself held secrets. The result of the Ash save is internal:
  it is never inspected for details and never surfaced. A crashed save is
  a crashed request, per the project's error-handling rules — the row's
  transactional replacement keeps the previous tuple intact either way.
  """

  use SoundShelfWeb, :controller

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection.Validations.RequiredGrants
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.OAuthAttempts
  alias SoundShelf.Yoto.Provider
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.Vault

  @session_key "yoto_oauth_binding"
  @audience "https://api.yotoplay.com"
  @callback_path "/settings/yoto/callback"

  @doc """
  Starts one authorization attempt and sends the browser to the provider.
  """
  def connect(conn, _params) do
    case configuration() do
      {:ok, config} -> authorize(conn, config)
      {:error, _reason} -> unavailable(conn)
    end
  end

  @doc """
  Completes one authorization attempt, whatever its outcome.
  """
  def callback(conn, params) do
    conn = callback_headers(conn)

    with binding when is_binary(binding) <- get_session(conn, @session_key),
         state when is_binary(state) <- params["state"],
         {:ok, verifier} <- OAuthAttempts.take(binding, state) do
      conn
      |> delete_session(@session_key)
      |> complete(params, verifier)
    else
      _no_matching_attempt -> failure(conn)
    end
  end

  defp authorize(conn, config) do
    binding = random_token()
    state = random_token()
    verifier = random_token()

    # One session carries one attempt: a fresh Connect discards the attempt
    # of the binding this session previously started, then replaces it.
    case get_session(conn, @session_key) do
      previous when is_binary(previous) -> OAuthAttempts.drop(previous)
      _no_previous -> :ok
    end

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

    # The answer is an empty-body redirect: Phoenix's `redirect/2` renders
    # an HTML fallback copy of the target URL, and this URL carries the
    # state. The browser needs only the Location header; nothing else may
    # carry the state's single-use value.
    conn
    |> put_session(@session_key, binding)
    |> put_resp_header("location", Provider.authorize_url() <> "?" <> query)
    |> send_resp(:found, "")
  end

  # The attempt is already consumed here: denial, provider errors and
  # malformed results are terminal and must never be replayable. The
  # presence of an `error` key is terminal in every shape — a denial
  # answer is the exact scalar only, and a list- or map-shaped error is
  # a malformed failure, never a code exchange.
  defp complete(conn, params, verifier) do
    cond do
      Map.has_key?(params, "error") ->
        if params["error"] == "access_denied", do: denial(conn), else: failure(conn)

      is_binary(params["code"]) and params["code"] != "" ->
        exchange(conn, params["code"], verifier)

      true ->
        failure(conn)
    end
  end

  # The vault readiness gate runs after the exchange and before the save:
  # encryption is the first use of stored credentials, and the gate exists
  # for exactly this decision. A vault that can no longer encrypt — the
  # configuration changed underneath a running vault, or it never had a
  # usable cipher — fails the connection with the same bounded feedback
  # instead of raising inside the save. The gate cannot close every race,
  # but it does not have to: the save is one atomic replacement either way.
  defp exchange(conn, code, verifier) do
    with {:ok, config} <- configuration(),
         {:ok, grant} <- TokenClient.exchange(code, verifier, config),
         :ready <- Vault.status(),
         {:ok, _connection} <- save(grant) do
      success(conn)
    else
      _failed -> failure(conn)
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

  @doc """
  The validated credentials configuration of a deployment whose routes
  agree with it.

  The configured callback URI is used verbatim, so it must name this
  controller's callback route exactly — a mismatched path means the
  deployment's configuration disagrees with its routes and fails closed
  as invalid configuration. The settings page shares this check so a
  configuration the flow cannot use renders Unavailable rather than an
  action that always fails.
  """
  @spec configuration() :: {:ok, map()} | {:error, :invalid_configuration}
  def configuration do
    with {:ok, config} <- Credentials.configuration(),
         {:ok, uri} <- URI.new(config.redirect_uri),
         true <- uri.path == @callback_path do
      {:ok, config}
    else
      _invalid -> {:error, :invalid_configuration}
    end
  end

  defp random_token do
    32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  end

  defp challenge(verifier) do
    :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
  end

  defp callback_headers(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
  end

  defp success(conn) do
    conn
    |> put_flash(:info, "Yoto connected.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp denial(conn) do
    conn
    |> put_flash(:info, "Yoto connection was not approved; nothing was connected.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp failure(conn) do
    conn
    |> put_flash(:error, "Yoto connection failed. No connection was stored.")
    |> redirect(to: ~p"/settings/yoto")
  end

  defp unavailable(conn) do
    conn
    |> put_flash(:error, "Yoto connection is unavailable.")
    |> redirect(to: ~p"/settings/yoto")
  end
end
