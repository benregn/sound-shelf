defmodule SoundShelf.Yoto.AppendOrchestrator do
  @moduledoc """
  Orchestrates one accepted append through the media pipeline, the claimed
  target hold, target authorization, the single write and read-only
  verification.

  The runner re-reads the append row and works only on a pending one. After
  the media pipeline it claims the append atomically — the durable
  single-target-write index makes the claim the serialization point of the
  whole read-modify-write: while one append holds a target, no other
  SoundShelf append to that target can claim, so the owned-listing and
  canonical-detail reads that follow the claim can never be stale with
  respect to another SoundShelf write. A claim that loses the race snoozes;
  the pending row keeps its active job and waits for the holder to settle.

  Inside the hold the flow reads the target fresh, authorizes it against
  the frozen owner, builds the candidate and records the verification
  evidence — chapter key, track reference and projection digest — before
  exactly one `update_playlist` POST goes out. Never a retry, never a
  create. Only a 200 is proof of a completed write: every other post-claim
  outcome — 4xx, 5xx, timeout, transport failure, malformed response,
  inconclusive verification — is unconfirmed, because no response status
  proves the write did not apply. Verification reads the canonical card
  and checks both the intended addition at the end and the preserved
  projection digest. Read-after-write lag is bounded by a few delayed
  re-reads; lag never converts into a rewrite.

  A refusal or failure is only ever committed while no write has happened.
  Once the write is sent, the row settles appended or unconfirmed — never
  refused — and the target hold survives every uncertain outcome.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Candidate
  alias SoundShelf.Yoto.Append.Evidence
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Append.Target
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.MediaUpload

  require Ash.Query
  require Logger

  @snooze_seconds 300
  @verify_attempts 3
  @verify_delay_ms 1_000

  @doc "Runs the append flow for one persisted pending append ID."
  @spec run(String.t()) :: :ok | {:error, atom()} | {:snooze, pos_integer()}
  def run(append_id) when is_binary(append_id) do
    case Yoto.get_append(append_id) do
      {:ok, %{status: :pending} = append} ->
        process(append)

      {:ok, _non_pending} ->
        :ok

      {:error, error} ->
        if AshError.not_found?(error), do: :ok, else: {:error, :append_read_failed}
    end
  end

  defp process(append) do
    if target_held?(append) do
      {:snooze, @snooze_seconds}
    else
      append_media(append)
    end
  end

  # Another append for the same playlist in appending or unconfirmed state
  # holds this one. The partial unique index prevents simultaneous holders,
  # so at most one blocking append exists. Snoozing keeps the serial queue
  # free for unrelated targets; a snooze never consumes a job attempt.
  defp target_held?(append) do
    SoundShelf.Yoto.Append
    |> Ash.Query.filter(
      playlist_id == ^append.playlist_id and
        id != ^append.id and
        status in [:appending, :unconfirmed]
    )
    |> Ash.exists?()
  end

  defp append_media(append) do
    case MediaUpload.upload(append.audiobook_id, append.marked_positions_ms) do
      {:ok, uploaded} ->
        case playlist_stage_token(uploaded) do
          {:ok, token} -> claim_for_write(append, %{uploaded | token: token})
          {:error, code} -> fail_before_write(append, code)
        end

      {:error, code} ->
        fail_before_write(append, code)
    end
  end

  # Whole-book media carries the token it always used. Marked media carries
  # none, so the playlist stage obtains fresh-enough credentials after media
  # preparation and before the target hold.
  defp playlist_stage_token(%{media: media, token: token})
       when is_map(media) and is_binary(token),
       do: {:ok, token}

  defp playlist_stage_token(_marked_upload), do: AccessToken.fetch_for_api()

  # The atomic pending-to-appending transition is the serialization point
  # of the whole read-modify-write: the durable single-target-write index
  # admits at most one holder per playlist. Everything target-dependent —
  # the final reads, the authorization, the candidate — happens only inside
  # the hold, so no concurrent SoundShelf write can invalidate them.
  defp claim_for_write(append, uploaded) do
    case Yoto.claim_append_write(append) do
      {:ok, claimed} ->
        authorize_target(claimed, uploaded)

      {:error, claim_error} ->
        if target_held?(append) do
          {:snooze, @snooze_seconds}
        else
          Logger.warning("event=yoto_append_claim_failed id=#{append.id} reason=#{bounded(claim_error)}")

          {:error, :claim_failed}
        end
    end
  end

  # Final pre-write reads, inside the target hold: the owned listing and
  # the canonical detail must still authorize the target against the frozen
  # owner identity. The write candidate is built from this final read —
  # never from the acceptance-time read, which may be stale after the
  # lengthy media work.
  defp authorize_target(claimed, uploaded) do
    with {:ok, mine_token} <- playlist_stage_token(uploaded),
         {:ok, mine} <- read_mine(mine_token),
         {:ok, detail_token} <- playlist_stage_token(uploaded),
         {:ok, detail} <- read_detail(detail_token, claimed.playlist_id),
         :ok <- check_target(claimed, mine, detail),
         {:ok, candidate} <- build_candidate(detail, uploaded) do
      record_evidence_and_write(claimed, %{uploaded | token: detail_token}, candidate)
    else
      {:error, code}
      when code in [
             :target_missing,
             :target_foreign,
             :target_deleted,
             :target_owner_changed,
             :target_shape,
             :target_unmeasurable,
             :target_unsupported,
             :target_full,
             :invalid_media
           ] ->
        refuse_before_write(claimed, code)

      {:error, code} ->
        fail_before_write(claimed, code)
    end
  end

  defp read_mine(token) do
    case Client.list_mine(token) do
      {:ok, mine} -> {:ok, mine}
      {:error, _reason} -> {:error, :connection_unavailable}
    end
  end

  defp read_detail(token, playlist_id) do
    case Client.get_card(token, playlist_id) do
      {:ok, card} -> {:ok, card}
      {:error, :not_found} -> {:error, :target_missing}
      {:error, :forbidden} -> {:error, :target_foreign}
      {:error, _reason} -> {:error, :connection_unavailable}
    end
  end

  defp check_target(append, mine, detail) do
    Target.authorize(append.playlist_id, mine, {:ok, detail}, append.owner_user_id)
  end

  defp build_candidate(detail, uploaded) do
    title = bounded_title(uploaded.title)

    if uploaded.media == nil do
      Candidate.build_many(detail, uploaded.parts)
    else
      Candidate.build(detail, uploaded.media, title)
    end
  end

  # The verification evidence — chapter key, track reference and projection
  # digest — is persisted before the write, so a crash at any later point
  # can still be investigated read-only. The write goes out only after the
  # evidence commit; an evidence write that cannot commit sends nothing.
  defp record_evidence_and_write(claimed, uploaded, candidate) do
    case record_evidence(claimed, candidate) do
      {:ok, %{status: :appending} = evidenced} ->
        write_once(evidenced, uploaded, candidate)

      {:ok, _settled_elsewhere} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp record_evidence(claimed, candidate) do
    evidence = evidence_attributes(claimed, candidate)

    settle_update(
      Yoto.record_append_evidence(claimed, evidence),
      claimed,
      :appending
    )
  end

  defp evidence_attributes(%{marked_positions_ms: positions}, candidate)
       when is_list(positions) do
    %{
      claim_chapter_key: nil,
      claim_track_reference: nil,
      claim_digest: candidate.digest,
      claim_suffix_count: length(candidate.chapters),
      claim_suffix_digest: Evidence.suffix_digest(candidate.suffix)
    }
  end

  defp evidence_attributes(_whole_append, candidate) do
    %{
      claim_chapter_key: candidate.chapter_key,
      claim_track_reference: candidate.track_reference,
      claim_digest: candidate.digest,
      claim_suffix_count: nil,
      claim_suffix_digest: nil
    }
  end

  # Exactly one write. Only a 200 is proof the write completed: every other
  # outcome is ambiguous because the request may have reached Yoto and no
  # response status — not even a validated 4xx, which an intermediary can
  # equally produce — proves the write was not and will not be applied.
  defp write_once(evidenced, uploaded, candidate) do
    case write_token(uploaded) do
      {:ok, token} -> write_once_with_token(evidenced, %{uploaded | token: token}, candidate)
      {:error, code} -> fail_before_write(evidenced, code)
    end
  end

  # Whole-book media keeps the token it always used. A marked upload carries
  # no trusted media-stage token: even though the final target read needed
  # one, the write boundary asks AccessToken again after the evidence commit
  # and uses that fresh-enough token for the single POST.
  defp write_token(%{media: media, token: token}) when is_map(media) and is_binary(token),
    do: {:ok, token}

  defp write_token(_marked), do: playlist_stage_token(%{token: nil})

  defp write_once_with_token(evidenced, uploaded, candidate) do
    case Client.update_playlist(uploaded.token, candidate.payload) do
      :ok ->
        verify_write(evidenced, uploaded, candidate)

      {:error, _ambiguous_or_invalid} ->
        mark_unconfirmed(evidenced)
    end
  end

  # Verification reads the canonical card after the write. Success requires
  # both the intended addition at the end and the preserved projection.
  # Bounded re-reads with short delays absorb provider consistency lag;
  # lag never converts into a rewrite.
  defp verify_write(evidenced, uploaded, candidate) do
    case verify_consistent(evidenced, uploaded, candidate, @verify_attempts) do
      :ok -> complete(evidenced)
      {:error, _reason} -> mark_unconfirmed(evidenced)
    end
  end

  defp verify_consistent(_evidenced, _uploaded, _candidate, 0), do: {:error, :verification_failed}

  defp verify_consistent(evidenced, uploaded, candidate, attempts_left) do
    case verify_once(evidenced, uploaded, candidate) do
      :ok ->
        :ok

      {:error, :lag} ->
        verify_sleep()
        verify_consistent(evidenced, uploaded, candidate, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_once(evidenced, uploaded, candidate) do
    token_result =
      if uploaded.media == nil do
        playlist_stage_token(uploaded)
      else
        {:ok, uploaded.token}
      end

    with {:ok, token} <- token_result,
         {:ok, card} <- get_verification_card(token, evidenced.playlist_id) do
      check_verification(card, evidenced, candidate)
    end
  end

  defp get_verification_card(token, playlist_id) do
    case Client.get_card(token, playlist_id) do
      {:ok, card} -> {:ok, card}
      {:error, _reason} -> {:error, :verification_read_failed}
    end
  end

  # Both the addition and the preservation must be visible. The addition
  # is the last chapter with the claimed key and track reference. The
  # preservation is the digest of the original chapters re-derived from
  # the canonical re-read.
  defp check_verification(card, %{marked_positions_ms: positions} = evidenced, _candidate)
       when is_list(positions) do
    case Evidence.classify_marked(card, evidenced) do
      :applied -> :ok
      :not_applied -> {:error, :lag}
      :inconclusive -> {:error, :verification_failed}
    end
  end

  defp check_verification(card, evidenced, candidate) do
    with :ok <- check_addition(card, evidenced) do
      check_preservation(card, evidenced, candidate)
    end
  end

  defp check_addition(card, evidenced) do
    chapters = card |> get_in(["content", "chapters"]) |> list_or_empty()

    case List.last(chapters) do
      %{"key" => key, "tracks" => tracks} when key == evidenced.claim_chapter_key ->
        if Projection.track_reference?(tracks, evidenced.claim_track_reference) do
          :ok
        else
          {:error, :addition_mismatch}
        end

      _missing_or_wrong_key ->
        {:error, :lag}
    end
  end

  defp check_preservation(card, evidenced, candidate) do
    original_count = projection_chapter_count(candidate)

    case Projection.extract_prefix(card, original_count) do
      {:ok, prefix} ->
        if Projection.digest(prefix) == evidenced.claim_digest do
          :ok
        else
          {:error, :preservation_mismatch}
        end

      {:error, :target_shape} ->
        {:error, :preservation_mismatch}
    end
  end

  defp projection_chapter_count(candidate) do
    candidate.projection |> Projection.chapters() |> length()
  end

  # A settlement that does not commit is never swallowed silently: the
  # anomaly is logged with its bounded reason and returned as the job's
  # error, so the discarded job records the failure and the sweeper can
  # reconcile the row. A mismatch because someone else already settled the
  # row is not an error — the settled row is the truth either way.
  defp complete(evidenced) do
    with {:ok, _appended} <-
           settle_update(Yoto.complete_append(evidenced), evidenced, :appending) do
      :ok
    end
  end

  defp mark_unconfirmed(evidenced) do
    with {:ok, _unconfirmed} <-
           settle_update(Yoto.mark_append_unconfirmed(evidenced), evidenced, :appending) do
      :ok
    end
  end

  defp fail_before_write(append, code) do
    with {:ok, _failed} <- settle_update(Yoto.fail_append(append, code), append, append.status) do
      :ok
    end
  end

  defp refuse_before_write(append, code) do
    with {:ok, _refused} <-
           settle_update(Yoto.refuse_append(append, code), append, append.status) do
      :ok
    end
  end

  # The settlement update either commits, or it did not happen because the
  # row already moved on — a racer settled it first, which is fine — or it
  # genuinely failed. The genuine failure is the only one worth an error:
  # the row is still in the state this flow needed to leave.
  defp settle_update(result, append, expected_from) do
    case result do
      {:ok, settled} ->
        {:ok, settled}

      {:error, update_error} ->
        if settled_elsewhere?(append, expected_from) do
          reloaded_as_settled(append)
        else
          Logger.warning("event=yoto_append_settle_failed id=#{append.id} reason=#{bounded(update_error)}")

          {:error, :settle_failed}
        end
    end
  end

  defp settled_elsewhere?(append, expected_from) do
    case Yoto.get_append(append.id) do
      {:ok, %{status: status}} -> status != expected_from
      {:error, _unreadable} -> false
    end
  end

  defp reloaded_as_settled(append) do
    case Yoto.get_append(append.id) do
      {:ok, reloaded} -> {:ok, reloaded}
      {:error, _unreadable} -> {:error, :settle_failed}
    end
  end

  # The bounded fine-grained reason of a failure, for the log only: no
  # payload, credential, URL or response body ever appears.
  defp bounded(error) do
    error
    |> inspect()
    |> String.replace(~r/[^\w\-.:]/, "")
    |> String.slice(0, 80)
  end

  # The title bound mirrors delivery: SQL counts code points, not grapheme
  # clusters, so a combining sequence is never split.
  defp bounded_title(title) do
    trimmed = String.trim(title)
    limit = 140

    if codepoint_length(trimmed) <= limit do
      trimmed
    else
      {prefix, _next} = title_prefix(String.graphemes(trimmed), limit, 0, [])
      prefix |> Enum.reverse() |> Enum.join() |> String.trim()
    end
  end

  defp title_prefix([grapheme | rest], limit, used, acc) do
    width = codepoint_length(grapheme)

    if used + width <= limit do
      title_prefix(rest, limit, used + width, [grapheme | acc])
    else
      {acc, grapheme}
    end
  end

  defp title_prefix([], _limit, _used, acc), do: {acc, nil}

  defp codepoint_length(text), do: text |> String.codepoints() |> length()

  defp list_or_empty(list) when is_list(list), do: list
  defp list_or_empty(_other), do: []

  # Test seam for the verification delay.
  defp verify_sleep do
    case Process.get({__MODULE__, :sleep}) do
      sleep when is_function(sleep, 1) -> sleep.(@verify_delay_ms)
      _system -> Process.sleep(@verify_delay_ms)
    end
  end
end
