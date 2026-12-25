defmodule SoundShelf.Yoto.Append.Changes.VerifyRecovery do
  @moduledoc """
  Verifies an unconfirmed append against the canonical playlist before release.

  Operator intent is never evidence. Before either recovery transition can
  commit, this change performs read-only canonical detail reads outside
  the database transaction and requires the playlist to prove the matching
  outcome exactly:

  - applied: the claimed chapter is last with its claimed track reference,
    and the preceding chapters still digest to the claimed pre-write
    projection;
  - not applied: two canonical reads, 60 seconds apart, both digest-match
    the whole pre-write projection. If a read instead proves the exact
    addition, the append resolves as applied.

  The second unchanged read bounds, but cannot eliminate, the delayed-write
  race: Yoto offers no way to prove a timed-out POST can never apply. The
  residual window is a write whose effect becomes visible only after the
  second unchanged read — more than 60 seconds after the first unchanged
  read. Every other shape is inconclusive and leaves the hold in place. The
  target owner must still be the frozen owner identity, so a reconnect
  cannot make a same-ID playlist in another account look like evidence.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Evidence
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.RuntimeReadiness

  @not_applied_settle_delay_ms 60_000

  @impl Ash.Resource.Change
  def change(changeset, opts, _context) do
    expected = Keyword.fetch!(opts, :expected)

    Ash.Changeset.before_transaction(changeset, fn changeset ->
      case verify(changeset.data, expected) do
        {:ok, outcome} -> AshStateMachine.transition_state(changeset, outcome_state(outcome))
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp verify(append, expected) when expected in [:applied, :not_applied] do
    with :ok <- unconfirmed(append),
         :ok <- readiness(),
         {:ok, token} <- access_token(),
         {:ok, card} <- canonical_card(token, append.playlist_id),
         :ok <- same_owner(card, append.owner_user_id),
         {:ok, observed} <- classify(card, append) do
      resolve_observed(append, token, expected, observed)
    end
  end

  defp resolve_observed(_append, _token, :applied, :applied), do: {:ok, :applied}

  defp resolve_observed(_append, _token, :applied, _observed), do: outcome_mismatch()

  # A positive exact addition is applied evidence even when the operator
  # started from the absence action: resolving it as failed would contradict
  # the canonical read.
  defp resolve_observed(_append, _token, :not_applied, :applied), do: {:ok, :applied}

  # One unchanged read proves only what was visible at that instant. Wait a
  # documented 60-second settle window and read again before releasing the
  # target hold as failed.
  defp resolve_observed(append, _token, :not_applied, :not_applied) do
    settle_sleep()

    with {:ok, second_token} <- access_token(),
         {:ok, second} <- canonical_card(second_token, append.playlist_id),
         :ok <- same_owner(second, append.owner_user_id),
         {:ok, second_observed} <- classify(second, append) do
      case second_observed do
        :not_applied -> {:ok, :not_applied}
        :applied -> {:ok, :applied}
        :inconclusive -> outcome_mismatch()
      end
    end
  end

  defp resolve_observed(_append, _token, :not_applied, :inconclusive), do: outcome_mismatch()

  defp outcome_state(:applied), do: :appended
  defp outcome_state(:not_applied), do: :failed

  defp outcome_mismatch do
    {:error, recovery_error(:outcome_unconfirmed, "The playlist does not confirm that outcome.")}
  end

  defp unconfirmed(%{status: :unconfirmed}), do: :ok

  defp unconfirmed(_append) do
    {:error, recovery_error(:not_unconfirmed, "Only an unconfirmed append can be resolved manually.")}
  end

  defp readiness do
    case RuntimeReadiness.append_readiness() do
      :ok -> :ok
      {:error, _reason} -> unavailable()
    end
  end

  defp access_token do
    case AccessToken.fetch() do
      {:ok, token} -> {:ok, token}
      {:error, _reason} -> unavailable()
    end
  end

  defp canonical_card(token, playlist_id) do
    case Client.get_card(token, playlist_id) do
      {:ok, card} -> {:ok, card}
      {:error, _reason} -> unavailable()
    end
  end

  defp same_owner(card, owner_user_id) do
    if Map.get(card, "userId") == owner_user_id and Map.get(card, "deleted") != true do
      :ok
    else
      {:error, recovery_error(:outcome_unconfirmed, "The playlist does not confirm that outcome.")}
    end
  end

  defp classify(card, %{marked_positions_ms: positions} = append) when is_list(positions) do
    {:ok, Evidence.classify_marked(card, append)}
  end

  defp classify(card, append) do
    if evidence_complete?(append) do
      classify_projection(card, append)
    else
      {:ok, :inconclusive}
    end
  end

  defp classify_projection(card, append) do
    case Projection.extract(card) do
      {:ok, projection} -> classify_chapters(projection, append)
      {:error, :target_shape} -> {:ok, :inconclusive}
    end
  end

  defp classify_chapters(projection, append) do
    chapters = Projection.chapters(projection)

    if applied_shape?(chapters, append) do
      classify_applied(projection, chapters, append.claim_digest)
    else
      classify_not_applied(projection, append.claim_digest)
    end
  end

  defp classify_applied(projection, chapters, expected_digest) do
    if prefix_digest_matches?(projection, chapters, expected_digest) do
      {:ok, :applied}
    else
      {:ok, :inconclusive}
    end
  end

  defp classify_not_applied(projection, expected_digest) do
    if Projection.digest(projection) == expected_digest do
      {:ok, :not_applied}
    else
      {:ok, :inconclusive}
    end
  end

  defp evidence_complete?(append) do
    is_binary(append.claim_chapter_key) and is_binary(append.claim_track_reference) and
      is_binary(append.claim_digest)
  end

  defp applied_shape?(chapters, append) do
    case List.last(chapters) do
      %{"key" => key, "tracks" => tracks} when key == append.claim_chapter_key ->
        Projection.track_reference?(tracks, append.claim_track_reference)

      _missing_or_wrong_key ->
        false
    end
  end

  defp prefix_digest_matches?(projection, chapters, expected_digest) do
    original = put_in(projection, ["content", "chapters"], Enum.drop(chapters, -1))
    Projection.digest(original) == expected_digest
  end

  defp unavailable do
    {:error,
     recovery_error(
       :verification_unavailable,
       "The playlist outcome could not be verified."
     )}
  end

  defp recovery_error(code, message) do
    InvalidArgument.exception(
      field: :status,
      message: message,
      vars: [code: code]
    )
  end

  # Test seam for the settle delay.
  defp settle_sleep do
    case Process.get({__MODULE__, :sleep}) do
      sleep when is_function(sleep, 1) -> sleep.(@not_applied_settle_delay_ms)
      _system -> Process.sleep(@not_applied_settle_delay_ms)
    end
  end
end
