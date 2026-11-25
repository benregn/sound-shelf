defmodule SoundShelf.Yoto.Provider do
  @moduledoc """
  The fixed Yoto login endpoints of the authorization-code flow.

  Production always uses the fixed `https://login.yotoplay.com` URLs; no
  runtime configuration can move them. Development and test may point the
  endpoints at a controlled provider through application configuration —
  a seam that exists so the browser journey can be exercised without a real
  Yoto account. Only `dev.exs` wires that configuration, and only from
  explicit operator environment variables; production configuration never
  sets it, so a deployed server cannot be redirected this way.
  """

  @authorize_url "https://login.yotoplay.com/authorize"
  @token_url "https://login.yotoplay.com/oauth/token"

  @doc "The authorization endpoint the browser is sent to."
  @spec authorize_url() :: String.t()
  def authorize_url do
    override(:authorize_url) || @authorize_url
  end

  @doc "The token endpoint the server exchanges codes with."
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
