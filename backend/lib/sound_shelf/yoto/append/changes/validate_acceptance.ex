defmodule SoundShelf.Yoto.Append.Changes.ValidateAcceptance do
  @moduledoc """
  Validates append acceptance before the write transaction starts.

  Filesystem reads, media probing, token refresh and provider reads must
  not run inside the short database transaction. They run in a
  `before_transaction` hook. The connection scope check runs in a
  `before_action` hook inside the transaction.

  Acceptance freezes the destination playlist title, the provider owner
  identity and the connection row ID so a reconnect cannot silently
  redirect the append.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Append.Target
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.Delivery.Changes.ValidateMaster

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> cast_accepted_audiobook_id()
    |> Ash.Changeset.before_transaction(fn changeset ->
      case validate_acceptance(changeset) do
        {:ok, frozen} -> freeze(changeset, frozen)
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
    |> Ash.Changeset.before_action(fn changeset ->
      case check_connection_scope() do
        :ok -> changeset
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp cast_accepted_audiobook_id(changeset) do
    SoundShelf.Yoto.Changes.CastAudiobookId.cast(changeset)
  end

  defp validate_acceptance(changeset) do
    with {:ok, audiobook_id} <- fetch_audiobook_id(changeset),
         :ok <- check_duplicate(changeset, audiobook_id),
         :ok <- validate_master(changeset, audiobook_id),
         {:ok, token} <- fetch_token() do
      read_and_authorize_target(changeset, token)
    end
  end

  # An existing unsettled append for this pair always wins over the current
  # target state: the useful answer is duplicate, not a re-validation of
  # the target. The partial unique index and its constraint translation
  # still decide concurrent races.
  defp check_duplicate(changeset, audiobook_id) do
    playlist_id = Ash.Changeset.get_argument(changeset, :playlist_id)

    if unsettled_pair_exists?(audiobook_id, playlist_id) do
      {:error, refusal(:duplicate)}
    else
      :ok
    end
  end

  defp unsettled_pair_exists?(audiobook_id, playlist_id) do
    SoundShelf.Yoto.Append
    |> Ash.Query.filter(
      audiobook_id == ^audiobook_id and playlist_id == ^playlist_id and
        status in [:pending, :appending, :unconfirmed]
    )
    |> Ash.exists?()
  end

  defp fetch_audiobook_id(changeset) do
    case Ash.Changeset.get_attribute(changeset, :audiobook_id) do
      nil -> {:error, refusal(:not_found)}
      audiobook_id -> {:ok, audiobook_id}
    end
  end

  defp validate_master(changeset, audiobook_id) do
    opts = [
      storage_root: Ash.Changeset.get_argument(changeset, :storage_root),
      probe: probe(changeset),
      stat: stat(changeset)
    ]

    case ValidateMaster.check_master(audiobook_id, opts) do
      :ok -> :ok
      {:error, code} -> {:error, refusal(code)}
    end
  end

  defp fetch_token do
    case AccessToken.fetch() do
      {:ok, token} -> {:ok, token}
      {:error, :unavailable} -> {:error, refusal(:connection_unavailable)}
      {:error, :reconnect_required} -> {:error, refusal(:reconnect_required)}
    end
  end

  defp read_and_authorize_target(changeset, token) do
    playlist_id = Ash.Changeset.get_argument(changeset, :playlist_id)

    with {:ok, mine} <- list_mine(token),
         {:ok, detail} <- get_card(token, playlist_id),
         :ok <- authorize(playlist_id, mine, detail) do
      freeze_target(changeset, detail)
    end
  end

  defp list_mine(token) do
    case Client.list_mine(token) do
      {:ok, mine} -> {:ok, mine}
      {:error, _reason} -> {:error, refusal(:connection_unavailable)}
    end
  end

  defp get_card(token, playlist_id) do
    case Client.get_card(token, playlist_id) do
      {:ok, card} -> {:ok, card}
      {:error, :not_found} -> {:error, refusal(:target_missing)}
      {:error, :forbidden} -> {:error, refusal(:target_foreign)}
      {:error, _reason} -> {:error, refusal(:connection_unavailable)}
    end
  end

  defp authorize(playlist_id, mine, detail) do
    case Target.authorize(playlist_id, mine, {:ok, detail}, nil) do
      :ok -> check_shape(detail)
      {:error, code} -> {:error, refusal(code)}
    end
  end

  # Early shape check: refuse playlists whose existing content cannot even
  # be projected. The authoritative measurement happens in the worker after
  # transcode, but a structurally broken target is knowable now.
  defp check_shape(detail) do
    case Projection.extract(detail) do
      {:ok, projection} -> check_measurable(projection)
      {:error, :target_shape} -> {:error, refusal(:target_shape)}
    end
  end

  defp check_measurable(projection) do
    case Projection.measure(projection) do
      {:ok, _measurement} -> :ok
      {:error, :target_unmeasurable} -> {:error, refusal(:target_unmeasurable)}
      {:error, :target_unsupported} -> {:error, refusal(:target_unsupported)}
    end
  end

  defp freeze_target(changeset, detail) do
    case Target.owner(detail) do
      {:ok, owner} ->
        title = Map.get(detail, "title", "")

        case Yoto.current_connection() do
          {:ok, %{id: connection_id}} when is_binary(connection_id) ->
            {:ok,
             %{
               owner_user_id: owner,
               playlist_title: title,
               connection_id: connection_id,
               playlist_id: Ash.Changeset.get_argument(changeset, :playlist_id)
             }}

          _no_connection ->
            {:error, refusal(:not_connected)}
        end

      {:error, :target_shape} ->
        {:error, refusal(:target_shape)}
    end
  end

  # The frozen destination metadata is only knowable after the provider
  # reads in before_transaction — after the changeset has been validated.
  # force_change_attribute is the controlled escape hatch: these are
  # server-derived values, never caller input.
  defp freeze(changeset, frozen) do
    changeset
    |> Ash.Changeset.force_change_attribute(:playlist_id, frozen.playlist_id)
    |> Ash.Changeset.force_change_attribute(:playlist_title, frozen.playlist_title)
    |> Ash.Changeset.force_change_attribute(:owner_user_id, frozen.owner_user_id)
    |> Ash.Changeset.force_change_attribute(:connection_id, frozen.connection_id)
  end

  # The scope check runs inside the transaction: the stored connection must
  # carry user:content:view for reads. An older connection without it must
  # be reconnected. The status check (connected, not reconnect-required) is
  # already covered by the token fetch; this checks only the grant.
  defp check_connection_scope do
    case Yoto.current_connection() do
      {:ok, nil} ->
        {:error, refusal(:not_connected)}

      {:ok, %{reconnect_required: true}} ->
        {:error, refusal(:reconnect_required)}

      {:ok, connection} ->
        scopes = Map.get(connection, :scopes) || []

        if "user:content:view" in scopes do
          :ok
        else
          {:error, refusal(:reconnect_required)}
        end
    end
  end

  defp probe(changeset) do
    case Ash.Changeset.get_argument(changeset, :probe) do
      nil -> &SoundShelf.Audio.probe/1
      probe when is_function(probe, 1) -> probe
    end
  end

  defp stat(changeset) do
    case Ash.Changeset.get_argument(changeset, :stat) do
      nil -> &File.stat/1
      stat when is_function(stat, 1) -> stat
    end
  end

  defp refusal(code) do
    InvalidArgument.exception(
      field: :audiobook_id,
      message: message(code),
      vars: [code: code]
    )
  end

  defp message(:not_found), do: "Audiobook not found"
  defp message(:not_ready), do: "Audiobook is not ready"
  defp message(:master_unavailable), do: "The master file is missing or unreadable"
  defp message(:invalid_media), do: "The master audio could not be validated"
  defp message(:unknown_duration), do: "A valid audio duration could not be determined"
  defp message(:too_long), do: "Audio must be shorter than 60 minutes"
  defp message(:too_large), do: "Audio must be no larger than 100,000,000 bytes"
  defp message(:not_connected), do: "Yoto is not connected"
  defp message(:reconnect_required), do: "Yoto must be reconnected"
  defp message(:connection_unavailable), do: "The Yoto connection is unavailable"
  defp message(:target_missing), do: "This playlist could not be found"
  defp message(:target_foreign), do: "This playlist does not belong to the connected account"
  defp message(:target_deleted), do: "This playlist has been deleted"
  defp message(:target_shape), do: "This playlist contains items that cannot be preserved"
  defp message(:target_unmeasurable), do: "This playlist's size cannot be determined"
  defp message(:target_unsupported), do: "This playlist contains unsupported content"
  defp message(:duplicate), do: "this audiobook already has an unsettled append to this playlist"
end
