defmodule SoundShelf.Yoto.AppendOrchestrator do
  @moduledoc """
  Orchestrates one accepted append through the media pipeline, target
  authorization, claimed write and read-only verification.

  The runner re-reads the append row, checks the target hold, uploads and
  transcodes the master, re-reads the owned listing and canonical detail,
  authorizes the target against the frozen owner, builds the write
  candidate, and only then uses the atomic `pending -> appending`
  transition as the single-write dispatch guard. The claim records the
  chapter key, track reference and digest as bounded verification evidence.

  After the claim, exactly one `update_playlist` POST goes out — never a
  retry, never a create. A validated 4xx is definitive refusal evidence:
  the provider rejected the write, so the append is refused. Every other
  post-claim outcome — timeout, 5xx, transport failure, malformed response,
  inconclusive verification — is unconfirmed. Verification reads the
  canonical card and checks both the intended addition at the end and the
  preserved projection digest. Read-after-write lag is bounded by a few
  delayed re-reads; lag never converts into a rewrite.

  While a target playlist has an unresolved write (appending or
  unconfirmed), further appends to the same target snooze rather than
  write. The hold blocks only that target; unrelated targets proceed.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Append.Candidate
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Append.Target
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.MediaUpload

  require Ash.Query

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
  # free for unrelated targets.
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
    case MediaUpload.upload(append.audiobook_id) do
      {:ok, uploaded} -> authorize_target(append, uploaded)
      {:error, code} -> fail_before_write(append, code)
    end
  end

  # Final pre-write reads: the owned listing and the canonical detail must
  # still authorize the target against the frozen owner identity. The write
  # candidate is built from this final read — not from the acceptance-time
  # read, which may be stale after the lengthy media work.
  defp authorize_target(append, uploaded) do
    with {:ok, mine} <- read_mine(uploaded.token),
         {:ok, detail} <- read_detail(uploaded.token, append.playlist_id),
         :ok <- check_target(append, mine, detail),
         {:ok, candidate} <- build_candidate(detail, uploaded) do
      claim_and_write(append, uploaded, candidate)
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
        refuse_before_write(append, code)

      {:error, code} ->
        fail_before_write(append, code)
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
    Candidate.build(detail, uploaded.media, title)
  end

  # The atomic pending-to-appending transition is the single-write dispatch
  # guard. It records the verification evidence — chapter key, track
  # reference and projection digest — so a crash at any point after the
  # claim can still be investigated read-only. A lost claim means someone
  # else holds the write; this append is done.
  defp claim_and_write(append, uploaded, candidate) do
    case claim(append, candidate) do
      {:ok, claimed} -> write_once(claimed, uploaded, candidate)
      {:error, _lost_claim} -> :ok
    end
  end

  defp claim(append, candidate) do
    Yoto.claim_append_write(append, %{
      claim_chapter_key: candidate.chapter_key,
      claim_track_reference: candidate.track_reference,
      claim_digest: candidate.digest
    })
  end

  # Exactly one write. A validated 4xx is definitive refusal evidence —
  # the provider understood and rejected the write, so the write never
  # happened. Everything else is unconfirmed: the request may have reached
  # Yoto, and no evidence proves otherwise.
  defp write_once(claimed, uploaded, candidate) do
    case Client.update_playlist(uploaded.token, candidate.payload) do
      :ok ->
        verify_write(claimed, uploaded, candidate)

      {:error, :rejected} ->
        refuse_after_claim(claimed, :write_rejected)

      {:error, :ambiguous} ->
        mark_unconfirmed(claimed)
    end
  end

  # Verification reads the canonical card after the write. Success requires
  # both the intended addition at the end and the preserved projection.
  # Bounded re-reads with short delays absorb provider consistency lag;
  # lag never converts into a rewrite.
  defp verify_write(claimed, uploaded, candidate) do
    case verify_consistent(claimed, uploaded, candidate, @verify_attempts) do
      :ok -> complete(claimed)
      {:error, _reason} -> mark_unconfirmed(claimed)
    end
  end

  defp verify_consistent(_claimed, _uploaded, _candidate, 0), do: {:error, :verification_failed}

  defp verify_consistent(claimed, uploaded, candidate, attempts_left) do
    case verify_once(claimed, uploaded, candidate) do
      :ok ->
        :ok

      {:error, :lag} ->
        verify_sleep()
        verify_consistent(claimed, uploaded, candidate, attempts_left - 1)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_once(claimed, uploaded, candidate) do
    case Client.get_card(uploaded.token, claimed.playlist_id) do
      {:ok, card} -> check_verification(card, claimed, candidate)
      {:error, _reason} -> {:error, :verification_read_failed}
    end
  end

  # Both the addition and the preservation must be visible. The addition
  # is the last chapter with the claimed key and track reference. The
  # preservation is the digest of the original chapters re-derived from
  # the canonical re-read.
  defp check_verification(card, claimed, candidate) do
    with :ok <- check_addition(card, claimed) do
      check_preservation(card, claimed, candidate)
    end
  end

  defp check_addition(card, claimed) do
    chapters = card |> get_in(["content", "chapters"]) |> list_or_empty()

    case List.last(chapters) do
      %{"key" => key, "tracks" => tracks} when key == claimed.claim_chapter_key ->
        if addition_track_matches?(tracks, claimed.claim_track_reference) do
          :ok
        else
          {:error, :addition_mismatch}
        end

      _missing_or_wrong_key ->
        {:error, :lag}
    end
  end

  defp addition_track_matches?(tracks, expected_reference) when is_list(tracks) do
    Enum.any?(tracks, fn
      %{"trackUrl" => url} -> url == expected_reference
      _other -> false
    end)
  end

  defp addition_track_matches?(_tracks, _expected_reference), do: false

  defp check_preservation(card, claimed, candidate) do
    original_count = projection_chapter_count(candidate)

    case Projection.extract_prefix(card, original_count) do
      {:ok, prefix} ->
        if Projection.digest(prefix) == claimed.claim_digest do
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

  defp complete(claimed) do
    case Yoto.complete_append(claimed) do
      {:ok, _appended} -> :ok
      {:error, _commit_failed} -> mark_unconfirmed(claimed)
    end
  end

  defp mark_unconfirmed(claimed) do
    case Yoto.mark_append_unconfirmed(claimed) do
      {:ok, _unconfirmed} -> :ok
      {:error, _not_committed} -> :ok
    end
  end

  defp refuse_after_claim(claimed, code) do
    case Yoto.refuse_append(claimed, code) do
      {:ok, _refused} -> :ok
      {:error, _not_committed} -> :ok
    end
  end

  defp fail_before_write(append, code) do
    case Yoto.fail_append(append, code) do
      {:ok, _failed} -> :ok
      {:error, _not_committed} -> :ok
    end
  end

  defp refuse_before_write(append, code) do
    case Yoto.refuse_append(append, code) do
      {:ok, _refused} -> :ok
      {:error, _not_committed} -> :ok
    end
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
