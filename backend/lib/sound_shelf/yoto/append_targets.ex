defmodule SoundShelf.Yoto.AppendTargets do
  @moduledoc """
  The owned playlists an append can target, read live from the provider.

  The picker on the audiobook page is advisory: acceptance re-reads and
  re-authorizes the target server-side, so the list only needs enough
  context to distinguish the destination — its title and its card ID.
  Entries without a usable ID or a nonblank title are dropped rather than
  presented as choices that acceptance would refuse. The domain owns this
  provider access; the web layer never calls the provider itself.
  """

  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.RuntimeReadiness

  @typedoc "One picker entry: the exact destination identity."
  @type target :: %{card_id: String.t(), title: String.t()}

  @doc """
  Lists the owned playlists of the connected account, sorted by title.

  The answer is the bounded connection reason when no token can be used,
  or `:unavailable` when the provider read fails or answers invalidly.
  """
  @spec list() ::
          {:ok, [target()]} | {:error, :not_connected | :reconnect_required | :unavailable}
  def list do
    with :ok <- connection_ready(),
         {:ok, token} <- access_token(),
         {:ok, cards} <- list_mine(token) do
      {:ok, targets(cards)}
    end
  end

  # The metadata-only readiness answers the connection state precisely —
  # never connected, marked for reconnection, missing the read grant or
  # usable — which the token layer alone cannot distinguish. A connection
  # stored before user:content:view was required surfaces as
  # reconnect-required here, not as a foreign playlist on confirm. No
  # credential is read for it. Both pass-through results already use
  # exactly the bounded answer shape this module documents.
  defp connection_ready, do: RuntimeReadiness.append_readiness()

  defp access_token, do: AccessToken.fetch()

  defp list_mine(token) do
    case Client.list_mine(token) do
      {:ok, cards} -> {:ok, cards}
      {:error, _reason} -> {:error, :unavailable}
    end
  end

  defp targets(cards) do
    cards
    |> Enum.map(&target/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(&String.downcase(&1.title))
  end

  # list_mine entries are already normalized to atom keys with a validated
  # card ID shape; the picker only drops blank or overlong titles, which
  # acceptance would refuse anyway.
  defp target(%{card_id: card_id, title: title}) when is_binary(title) do
    trimmed = String.trim(title)

    if trimmed != "" and String.length(trimmed) <= 140 do
      %{card_id: card_id, title: trimmed}
    end
  end

  defp target(_entry), do: nil
end
