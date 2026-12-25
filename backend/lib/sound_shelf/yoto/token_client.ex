defmodule SoundShelf.Yoto.TokenClient do
  @moduledoc """
  Exchanges Yoto authorization codes with PKCE and refresh tokens, and validates
  the returned grants.

  Exchanges are single-shot, without retries or redirects. Failures expose bounded
  reasons rather than provider response bodies; credential persistence is the caller's job.
  """

  alias SoundShelf.Yoto.Connection.Validations.RequiredGrants
  alias SoundShelf.Yoto.Provider

  @type configuration :: %{
          client_id: String.t(),
          redirect_uri: String.t(),
          token_key: binary()
        }

  @type grant :: %{
          tokens: %{access_token: String.t(), refresh_token: String.t()},
          expires_at: DateTime.t(),
          scopes: [String.t()]
        }

  @type failure ::
          :upstream_rejected | :upstream_error | :request_failed | :invalid_response

  # Cap provider expiry at one year to reject implausible values and prevent calendar overflow.
  @max_expires_in 31_536_000

  @doc """
  Exchanges `code` using its PKCE `verifier` and validated credentials configuration.

  Sends the configured callback URI verbatim. Returns tokens, a computed expiry and
  provider-confirmed scopes, or `{:error, reason}` without exposing response details.
  """
  @spec exchange(String.t(), String.t(), configuration()) :: {:ok, grant()} | {:error, failure()}
  def exchange(code, verifier, %{client_id: client_id, redirect_uri: redirect_uri})
      when is_binary(code) and is_binary(verifier) do
    request_grant(
      grant_type: "authorization_code",
      client_id: client_id,
      redirect_uri: redirect_uri,
      code: code,
      code_verifier: verifier
    )
  end

  @doc """
  Sends `refresh_token` once for a rotated pair. The old refresh token is consumed by
  the provider even when this returns an error, so callers must never send it again.
  """
  @spec refresh(String.t(), configuration()) :: {:ok, grant()} | {:error, failure()}
  def refresh(refresh_token, %{client_id: client_id}, opts \\ []) when is_binary(refresh_token) do
    request_grant(
      [grant_type: "refresh_token", client_id: client_id, refresh_token: refresh_token],
      opts
    )
  end

  defp request_grant(form, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 30_000)

    options = [
      method: :post,
      url: Provider.token_url(),
      form: form,
      raw: true,
      decode_body: false,
      redirect: false,
      retry: false,
      connect_options: [timeout: min(15_000, timeout)],
      receive_timeout: timeout,
      request_timeout: timeout
    ]

    case options |> merge_test_transport() |> Req.new() |> Req.request() do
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

  # The transport seam exists only in test compilation: test-registered
  # options isolate each test's HTTP stub without changing global
  # configuration, and the LiveView channel reaches them through the
  # nearest `$callers` registration. Production requests always use the
  # fixed options above.
  if Mix.env() == :test do
    defp merge_test_transport(options) do
      case SoundShelf.Yoto.TestTransport.fetch(__MODULE__) do
        test_options when is_list(test_options) -> Keyword.merge(options, test_options)
        _unregistered -> options
      end
    end
  else
    defp merge_test_transport(options), do: options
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
         tokens: %{access_token: access_token, refresh_token: refresh_token},
         expires_at: expires_at,
         scopes: scopes
       }}
    else
      _invalid -> {:error, :invalid_response}
    end
  end

  # Reject whitespace and controls now so stored tokens can later be used in HTTP headers.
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

  # RFC 6749 permits only ASCII space between scope tokens, not arbitrary whitespace.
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
