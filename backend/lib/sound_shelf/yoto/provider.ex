defmodule SoundShelf.Yoto.Provider do
  @moduledoc """
  Resolves Yoto login endpoints.

  Defaults point to `login.yotoplay.com`. Development and test compilation can
  use application overrides for controlled-provider browser checks; production
  compilation always uses the fixed Yoto endpoints.
  """

  @authorize_url "https://login.yotoplay.com/authorize"
  @token_url "https://login.yotoplay.com/oauth/token"
  @overrides_enabled Mix.env() in [:dev, :test]

  @doc "Returns the authorization URL; dev/test builds honor overrides, production uses Yoto's fixed endpoint."
  @spec authorize_url() :: String.t()
  if @overrides_enabled do
    def authorize_url do
      override(:authorize_url) || @authorize_url
    end
  else
    def authorize_url, do: @authorize_url
  end

  @doc "Returns the token URL; dev/test builds honor overrides, production uses Yoto's fixed endpoint."
  @spec token_url() :: String.t()
  if @overrides_enabled do
    def token_url do
      override(:token_url) || @token_url
    end
  else
    def token_url, do: @token_url
  end

  if @overrides_enabled do
    defp override(key) do
      :sound_shelf
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(key)
    end
  end
end
