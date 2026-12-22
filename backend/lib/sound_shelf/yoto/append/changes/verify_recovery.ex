defmodule SoundShelf.Yoto.Append.Changes.VerifyRecovery do
  @moduledoc """
  Verifies an unconfirmed append against the canonical playlist before release.

  Operator intent is never evidence. Before either recovery transition can
  commit, this change performs one read-only canonical detail read outside
  the database transaction and requires the playlist to prove the matching
  outcome exactly:

  - applied: the claimed chapter is last with its claimed track reference,
    and the preceding chapters still digest to the claimed pre-write
    projection;
  - not applied: the whole current projection still digest-matches that
    pre-write projection.

  Every other shape is inconclusive and leaves the hold in place. The target
  owner must still be the frozen owner identity, so a reconnect cannot make
  a same-ID playlist in another account look like evidence.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.RuntimeReadiness

  @impl Ash.Resource.Change
  def change(changeset, opts, _context) do
    expected = Keyword.fetch!(opts, :expected)

    Ash.Changeset.before_transaction(changeset, fn changeset ->
      case verify(changeset.data, expected) do
        :ok -> changeset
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
      if observed == expected do
        :ok
      else
        {:error, recovery_error(:outcome_unconfirmed, "The playlist does not confirm that outcome.")}
      end
    end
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
end
