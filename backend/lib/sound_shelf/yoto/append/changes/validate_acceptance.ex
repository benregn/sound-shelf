defmodule SoundShelf.Yoto.Append.Changes.ValidateAcceptance do
  @moduledoc """
  Validates append acceptance before the write transaction starts.

  Filesystem reads, media probing, token refresh and provider reads must
  not run inside the short database transaction. They run in a
  `before_transaction` hook. The stored-grant check runs before any
  provider read: a connection stored without `user:content:view` can list
  owned cards but reads details as foreign, so it must surface as
  reconnect-required — never as a target refusal.

  Acceptance freezes the destination playlist title and the provider owner
  identity so a reconnect cannot silently redirect the append.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Append.Target
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.Delivery.Changes.ValidateMaster
  alias SoundShelf.Yoto.RuntimeReadiness
  alias SoundShelf.Yoto.ValidationOptions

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
  end

  defp cast_accepted_audiobook_id(changeset) do
    SoundShelf.Yoto.Changes.CastAudiobookId.cast(changeset)
  end

  defp validate_acceptance(changeset) do
    with {:ok, audiobook_id} <- fetch_audiobook_id(changeset),
         :ok <- check_duplicate(changeset, audiobook_id),
         :ok <- check_append_scope(),
         {:ok, positions} <- validate_master(changeset, audiobook_id),
         {:ok, token} <- fetch_token(),
         {:ok, target} <- read_and_authorize_target(changeset, token) do
      {:ok, Map.put(target, :marked_positions_ms, positions)}
    end
  end

  # The stored-grant check precedes every provider read: without
  # user:content:view the detail read answers 403, which is indistinguishable
  # from a foreign target at the provider boundary — so the grant is proven
  # locally first, and a missing grant is the reconnect refusal.
  defp check_append_scope do
    case RuntimeReadiness.append_readiness() do
      :ok -> :ok
      {:error, :not_connected} -> {:error, refusal(:not_connected)}
      {:error, :reconnect_required} -> {:error, refusal(:reconnect_required)}
      {:error, :unavailable} -> {:error, refusal(:connection_unavailable)}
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
    opts =
      [
        storage_root: Ash.Changeset.get_argument(changeset, :storage_root),
        stat: ValidationOptions.stat(changeset)
      ] ++ ValidationOptions.probe_option(changeset)

    case ValidateMaster.check_accepted_selection(
           audiobook_id,
           Ash.Changeset.get_argument(changeset, :segmentation),
           opts
         ) do
      {:ok, positions} -> {:ok, positions}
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

        {:ok,
         %{
           owner_user_id: owner,
           playlist_title: title,
           playlist_id: Ash.Changeset.get_argument(changeset, :playlist_id)
         }}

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
    |> Ash.Changeset.force_change_attribute(:marked_positions_ms, frozen.marked_positions_ms)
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

  defp message(:no_chapter_marks), do: "mark a chapter first"

  defp message(:chapter_conflict),
    do: "chapter marks and the master file disagree, or a chapter save is in progress"

  defp message(:marked_chapters_do_not_fit),
    do: "the marked chapters cannot fit the Yoto playlist constraints"

  defp message(:chapter_audio_failed), do: "a playable chapter part could not be prepared"
end
