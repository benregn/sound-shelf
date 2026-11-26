defmodule SoundShelf.Yoto.Provider do
  @moduledoc """
  Resolves Yoto login endpoints, using application overrides when configured.

  Defaults point to `login.yotoplay.com`. Overrides support controlled-provider
  browser checks; this module does not restrict them by runtime environment.
  """

  @authorize_url "https://login.yotoplay.com/authorize"
  @token_url "https://login.yotoplay.com/oauth/token"

  @doc "Returns the configured authorization URL, falling back to Yoto's `/authorize` endpoint."
  @spec authorize_url() :: String.t()
  def authorize_url do
    override(:authorize_url) || @authorize_url
  end

  @doc "Returns the configured token URL, falling back to Yoto's `/oauth/token` endpoint."
  @spec token_url() :: String.t()
  def token_url do
    override(:token_url) || @token_url
  end

  defp override(key) do
    :sound_shelf
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(key)
  end
end
