defmodule SoundShelf.Yoto.AccessToken do
  @moduledoc """
  Returns a usable in-memory Yoto access token to the single `yoto` queue consumer.

  An access token valid beyond a short margin is reused. Otherwise the row is marked
  reconnect-required, the stored refresh token is sent once, and the rotated pair is
  saved (clearing the mark) before the new access token is returned. Any failure or
  crash leaves the mark, so a consumed refresh token is never sent again. Call outside
  database transactions; never put the token in job arguments, logs or client payloads.
  The web layer exchanges codes but never calls this module.
  """

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Connection
  alias SoundShelf.Yoto.Credentials
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.Vault

  require Logger

  # Refresh slightly early so the token does not expire during the request that uses it.
  @expiry_margin_seconds 60

  @doc """
  Returns the current access token, refreshing it when expired. `:unavailable` means Yoto
  configuration or encryption cannot be used; `:reconnect_required` means the user must
  connect again from `/settings/yoto`.
  """
  @spec fetch(keyword()) :: {:ok, String.t()} | {:error, :unavailable | :reconnect_required}
  def fetch(opts \\ []) do
    with {:ok, config} <- configuration(),
         {:ok, connection} <- usable_connection() do
      tokens = stored_tokens(connection)

      if fresh?(connection.expires_at) do
        {:ok, tokens.access_token}
      else
        refresh(connection, tokens.refresh_token, config, opts)
      end
    end
  end

  @doc """
  Returns an access token in the failure vocabulary shared by Yoto API stages.

  Configuration or encryption unavailability is not distinguishable to the
  caller from an absent usable connection, so both API orchestrators use the
  bounded `:connection_unavailable` code while reconnect failure remains
  actionable as `:reconnect_required`.
  """
  @spec fetch_for_api(keyword()) ::
          {:ok, String.t()} | {:error, :connection_unavailable | :reconnect_required}
  def fetch_for_api(opts \\ []) do
    case fetch(opts) do
      {:ok, token} -> {:ok, token}
      {:error, :reconnect_required} -> {:error, :reconnect_required}
      {:error, :unavailable} -> {:error, :connection_unavailable}
    end
  end

  defp configuration do
    with {:ok, config} <- Credentials.configuration(),
         :ready <- Vault.status() do
      {:ok, config}
    else
      _unusable -> {:error, :unavailable}
    end
  end

  defp usable_connection do
    case Yoto.current_connection() do
      {:ok, %Connection{reconnect_required: false} = connection} -> {:ok, connection}
      {:ok, _missing_or_marked} -> {:error, :reconnect_required}
    end
  end

  # AshCloak returns untagged terms without the map cast, so revalidate before use.
  defp stored_tokens(connection) do
    {:ok, %{tokens: tokens}} = Ash.load(connection, :tokens)
    %{constraints: constraints} = Ash.Resource.Info.calculation(Connection, :tokens)

    {:ok, %{access_token: _access, refresh_token: _refresh} = tokens} =
      Ash.Type.apply_constraints(:map, tokens, constraints)

    tokens
  end

  defp fresh?(expires_at) do
    DateTime.compare(expires_at, DateTime.add(DateTime.utc_now(), @expiry_margin_seconds)) == :gt
  end

  defp refresh(connection, refresh_token, config, opts) do
    # Mark first: if anything below fails or crashes, the old token is never resent.
    {:ok, _marked} = Yoto.require_reconnection(connection)

    with {:ok, grant} <- TokenClient.refresh(refresh_token, config, opts),
         {:ok, _saved} <- Yoto.save_connection(grant) do
      {:ok, grant.tokens.access_token}
    else
      {:error, reason} ->
        # The stored outcome is always the same reconnect-required mark, so
        # this bounded failure-class atom is the only evidence a post-hoc
        # operator investigation has. Never log tokens or response data.
        bounded = if is_atom(reason), do: reason, else: :save_failed

        Logger.warning("event=yoto_refresh_failed reason=#{bounded}")

        {:error, :reconnect_required}
    end
  end
end
