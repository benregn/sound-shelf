defmodule SoundShelf.Yoto.Provider do
  @authorize_url "https://login.yotoplay.com/authorize"
  @token_url "https://login.yotoplay.com/oauth/token"

  @spec authorize_url() :: String.t()
  def authorize_url do
    override(:authorize_url) || @authorize_url
  end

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
