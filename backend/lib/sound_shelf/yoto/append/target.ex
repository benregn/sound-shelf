defmodule SoundShelf.Yoto.Append.Target do
  @moduledoc """
  The authorization decision of one append target.

  Ownership is proven by membership in the owned listing of the final read —
  never by detail alone, because the detail endpoint answers deleted cards
  and cards the account does not own. The detail contributes the deleted
  flag, the shape and the provider identity of the owner. Every unreadable
  or contradictory combination refuses in the safe direction; operational
  read failures never reach this module, because a failed read is not
  evidence about the target.

  The frozen owner identity is the reconnect guard: a target whose provider
  `userId` no longer matches the identity frozen at acceptance is not the
  destination the user confirmed, however it became visible.
  """

  @type refusal :: :target_missing | :target_foreign | :target_deleted | :target_owner_changed

  @doc """
  Authorizes one target against the owned listing, its canonical detail and
  the frozen owner identity.

  `mine` is the parsed owned listing, `detail` the detail read result of the
  target, and `frozen_owner` the provider owner identity frozen at
  acceptance — or nil at acceptance time itself, when no identity has been
  frozen yet.
  """
  @spec authorize(
          String.t(),
          [%{card_id: String.t(), title: String.t()}],
          {:ok, map()} | {:error, atom()},
          String.t() | nil
        ) ::
          :ok | {:error, refusal()}
  def authorize(card_id, mine, detail, frozen_owner)
      when is_binary(card_id) and is_list(mine) do
    with :ok <- detail_authorization(card_id, detail),
         :ok <- membership_authorization(card_id, mine) do
      owner_authorization(detail, frozen_owner)
    end
  end

  defp detail_authorization(_card_id, {:error, :not_found}), do: {:error, :target_missing}

  defp detail_authorization(_card_id, {:error, :forbidden}), do: {:error, :target_foreign}

  # Operational read failures are mapped before this module in the current
  # flow. If a future caller forgets, an unclassified detail error still
  # fails closed: ownership is unproven, never implicitly authorized.
  defp detail_authorization(_card_id, {:error, _unexpected}), do: {:error, :target_foreign}

  defp detail_authorization(_card_id, {:ok, card}) do
    if Map.get(card, "deleted") == true do
      {:error, :target_deleted}
    else
      :ok
    end
  end

  # Membership in the owned listing is the ownership proof. A readable,
  # non-deleted detail whose card is absent from the owned listing is a
  # contradiction the provider never explains: ownership is unproven, so the
  # target is not a destination.
  defp membership_authorization(card_id, mine) do
    if Enum.any?(mine, &(&1.card_id == card_id)) do
      :ok
    else
      {:error, :target_foreign}
    end
  end

  defp owner_authorization(_detail, nil), do: :ok

  defp owner_authorization({:ok, card}, frozen_owner) when is_binary(frozen_owner) do
    if Map.get(card, "userId") == frozen_owner do
      :ok
    else
      {:error, :target_owner_changed}
    end
  end

  defp owner_authorization(_detail, _frozen_owner), do: {:error, :target_owner_changed}

  @doc """
  The provider owner identity of one canonical card.

  A card without a usable `userId` can never prove that a later write lands
  in the same account, so it is as unreadable as a broken shape.
  """
  @spec owner(map()) :: {:ok, String.t()} | {:error, :target_shape}
  def owner(card) when is_map(card) do
    case Map.get(card, "userId") do
      owner when is_binary(owner) ->
        if owner == "", do: {:error, :target_shape}, else: {:ok, owner}

      _missing_or_invalid ->
        {:error, :target_shape}
    end
  end
end
