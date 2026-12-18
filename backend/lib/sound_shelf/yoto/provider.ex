defmodule SoundShelf.Yoto.Provider do
  @moduledoc """
  Resolves Yoto login endpoints.

  Defaults point to `login.yotoplay.com`. Development and test compilation can
  use application overrides for controlled-provider browser checks; production
  compilation always uses the fixed Yoto endpoints.
  """

  @authorize_url "https://login.yotoplay.com/authorize"
  @token_url "https://login.yotoplay.com/oauth/token"

  @doc "Returns the dev/test-configured authorization URL, falling back to Yoto's `/authorize` endpoint."
  @spec authorize_url() :: String.t()
  if Mix.env() in [:dev, :test] do
    def authorize_url do
      override(:authorize_url) || @authorize_url
    end
  else
    def authorize_url, do: @authorize_url
  end

  @doc "Returns the dev/test-configured token URL, falling back to Yoto's `/oauth/token` endpoint."
  @spec token_url() :: String.t()
  if Mix.env() in [:dev, :test] do
    def token_url do
      override(:token_url) || @token_url
    end
  else
    def token_url, do: @token_url
  end

  if Mix.env() in [:dev, :test] do
    defp override(key) do
      :sound_shelf
      |> Application.get_env(__MODULE__, [])
      |> Keyword.get(key)
    end
  end
end
