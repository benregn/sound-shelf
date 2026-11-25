defmodule SoundShelf.Yoto.TokenClient do
  @moduledoc """
  The one-shot authorization-code exchange of the Yoto connection flow.

  The client posts the form-encoded exchange once to the fixed token
  endpoint with the public client id, the configured callback URI verbatim,
  the callback's code and the server-side PKCE verifier. There is no client
  secret: the registered client is public and the verifier is its proof.
  Transport security is the ordinary verified-TLS `Req`/`Mint` stack —
  nothing here configures TLS, because any configuration could weaken it.
  Redirects and automatic retries are disabled: a code is single-use, so a
  response that never arrived means the connection fails, not retries.

  The response is validated before anything is trusted: HTTP 200, a JSON
  object, a Bearer token type, usable nonempty access/refresh strings
  without whitespace or control characters, a positive bounded expiry, and
  an explicit `scope` field confirming every required grant. An absent or
  malformed `scope` fails closed — requested grants are never treated as
  confirmed. The expiry is computed from `expires_in` alone; the optional
  provider `expires_at` is never trusted.

  Every failure is a bounded atom. Provider error bodies, response data and
  exception details never leave the client: they can carry descriptions,
  echoes of the code, or worse, and none of them help the operator more
  than the fixed feedback does. The web layer maps every failure to the
  same generic outcome, so the reasons exist for test assertions and future
  diagnostics only.

  Token refresh is not here: the single `yoto` queue consumer owns refresh
  when delivery exists. This client exchanges authorization codes and
  nothing else.
  """

  alias SoundShelf.Yoto.Connection.Validations.RequiredGrants
  alias SoundShelf.Yoto.Provider

  @type configuration :: %{
          client_id: String.t(),
          redirect_uri: String.t(),
          token_key: binary()
        }

  @type grant :: %{
          access_token: String.t(),
          refresh_token: String.t(),
          expires_at: DateTime.t(),
          scopes: [String.t()]
        }

  @type failure ::
          :upstream_rejected | :upstream_error | :request_failed | :invalid_response

  # An access token outlives its usefulness long before a year; a larger
  # expiry is a provider error, not a longer connection. The bound also
  # keeps the computed expiry representable without a calendar overflow.
  @max_expires_in 31_536_000

  @doc """
  Exchanges one authorization code for the token pair of one connection.

  `config` is the validated credentials configuration; its callback URI is
  sent verbatim, exactly as the authorization request used it. Returns the
  validated pair, the computed expiry and the confirmed scopes, or a
  bounded failure.
  """
  @spec exchange(String.t(), String.t(), configuration()) :: {:ok, grant()} | {:error, failure()}
  def exchange(code, verifier, %{client_id: client_id, redirect_uri: redirect_uri})
      when is_binary(code) and is_binary(verifier) do
    options = [
      method: :post,
      url: Provider.token_url(),
      form: [
        grant_type: "authorization_code",
        client_id: client_id,
        redirect_uri: redirect_uri,
        code: code,
        code_verifier: verifier
      ],
      raw: true,
      decode_body: false,
      redirect: false,
      retry: false,
      connect_options: [timeout: 15_000],
      receive_timeout: 30_000
    ]

    # A test seam only: the locked `Req.Test` plug is injected through the
    # process dictionary by the test suite. Production code never sets it.
    options = Keyword.merge(options, Process.get({__MODULE__, :req_test_options}, []))

    case options |> Req.new() |> Req.request() do
      {:ok, %{status: 200, body: body}} when is_binary(body) ->
        validate_body(body)

      {:ok, %{status: status}} when status in 400..499 ->
        {:error, :upstream_rejected}

      {:ok, _response} ->
        {:error, :upstream_error}

      {:error, _exception} ->
        {:error, :request_failed}
    end
  end

  defp validate_body(body) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(body),
         {:ok, access_token} <- usable_token(decoded["access_token"]),
         {:ok, refresh_token} <- usable_token(decoded["refresh_token"]),
         :ok <- validate_token_type(decoded["token_type"]),
         {:ok, expires_at} <- validate_expiry(decoded["expires_in"]),
         {:ok, scopes} <- validate_grants(decoded["scope"]) do
      {:ok,
       %{
         access_token: access_token,
         refresh_token: refresh_token,
         expires_at: expires_at,
         scopes: scopes
       }}
    else
      _invalid -> {:error, :invalid_response}
    end
  end

  # Tokens must sit inside a Bearer header when delivery uses them, so
  # anything outside printable non-space ASCII is refused here rather than
  # at the header boundary. That alphabet covers every documented token
  # shape; anything else is not a usable token.
  defp usable_token(token) when is_binary(token) do
    if Regex.match?(~r/\A[!-~]+\z/, token) do
      {:ok, token}
    else
      :error
    end
  end

  defp usable_token(_token), do: :error

  defp validate_token_type(token_type) when is_binary(token_type) do
    if String.downcase(token_type) == "bearer", do: :ok, else: :error
  end

  defp validate_token_type(_token_type), do: :error

  defp validate_expiry(expires_in)
       when is_integer(expires_in) and expires_in > 0 and expires_in <= @max_expires_in do
    {:ok, DateTime.add(DateTime.utc_now(), expires_in, :second)}
  end

  defp validate_expiry(_expires_in), do: :error

  # The granted scopes are confirmed only by the provider's own `scope`
  # field. When it is absent, malformed or missing a required grant, the
  # exchange fails closed — the requested scopes are never assumed granted.
  # Malformed includes anything outside the RFC 6749 scope grammar, whose
  # only separator is the ASCII space: a tab or newline does not separate
  # tokens, so a scope carrying one is one invalid token, not two grants.
  @scope_grammar ~r/\A[!#-\[\]-~]+( [!#-\[\]-~]+)*\z/

  defp validate_grants(scope) when is_binary(scope) do
    if Regex.match?(@scope_grammar, scope) do
      granted = scope |> String.split(" ") |> Enum.uniq()

      if Enum.all?(RequiredGrants.required(), &(&1 in granted)) do
        {:ok, granted}
      else
        :error
      end
    else
      :error
    end
  end

  defp validate_grants(_scope), do: :error
end
