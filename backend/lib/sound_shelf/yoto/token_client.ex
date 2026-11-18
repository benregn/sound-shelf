defmodule SoundShelf.Yoto.TokenClient do
  @moduledoc """
  Narrow, single-request Yoto authorization-code exchange. Provider response
  values are validated here before the caller persists credentials.
  """

  @token_url "https://login.yotoplay.com/oauth/token"

  def exchange(code, verifier, configuration) do
    options = [
      url: @token_url,
      form: [
        grant_type: "authorization_code",
        client_id: configuration.client_id,
        code: code,
        redirect_uri: configuration.redirect_uri,
        code_verifier: verifier
      ],
      headers: [{"accept", "application/json"}],
      redirect: false,
      retry: false,
      receive_timeout: 10_000
    ]

    options = Keyword.merge(options, Process.get({__MODULE__, :req_options}, []))

    case Req.post(options) do
      {:ok, %Req.Response{status: 200, body: body}} when is_map(body) -> validate(body)
      _failure -> {:error, :provider_failure}
    end
  end

  defp validate(body) do
    scopes = body["scope"] |> scope_list()

    with access when is_binary(access) and byte_size(access) > 0 <- body["access_token"],
         refresh when is_binary(refresh) and byte_size(refresh) > 0 <- body["refresh_token"],
         expires when is_integer(expires) and expires > 0 and expires <= 31_536_000 <-
           body["expires_in"],
         true <- Enum.all?(["offline_access", "user:content:manage"], &(&1 in scopes)) do
      {:ok,
       %{
         tokens: %{access_token: access, refresh_token: refresh},
         expires_at: DateTime.add(DateTime.utc_now(), expires, :second),
         scopes: scopes
       }}
    else
      _invalid -> {:error, :provider_failure}
    end
  end

  defp scope_list(value) when is_binary(value), do: String.split(value, " ", trim: true)
  defp scope_list(_value), do: []
end
