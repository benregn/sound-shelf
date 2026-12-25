defmodule SoundShelf.Yoto.DeliveryOrchestrator do
  @moduledoc """
  Orchestrates one accepted audiobook through Yoto's upload and playlist flow.

  The runner re-reads the delivery row and the owned ready master, hashes and
  streams the unchanged file, validates the provider's transcode result, and
  only then uses the atomic `pending -> creating` transition as the single
  playlist-create dispatch guard. A lost create reply or local association
  write records `unknown` when that guarded update commits; otherwise
  `creating` remains intact. Neither state can be retried or replayed into
  another create.

  The size check, the checksum and the upload all read one private hard link
  of the master in the master's own directory. A chapter write replaces the
  master path atomically, so without the stable view a replacement between
  the checksum and the upload would hash one version and upload another.
  The hard link shares the master's inode — private exactly like the master
  — and keeps that version readable under the extra name even when the
  master path is replaced or removed mid-delivery. The link is released
  after the upload; releasing it only removes the extra name, never the
  master itself.

  Media reads, probing, hashing, sleeps and HTTP stay outside database
  transactions. The runner never converts or writes the master, and it stores
  no token, signed URL, path or provider response on the delivery row. It is a
  plain module so this orchestration can be tested without Oban job mechanics.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Library
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.MediaUpload

  require Logger

  @title_length 140

  @doc "Runs the delivery flow for one persisted pending delivery ID."
  @spec run(String.t()) :: :ok | {:error, atom()}
  def run(delivery_id) when is_binary(delivery_id) do
    case Yoto.get_delivery(delivery_id) do
      {:ok, %{status: :pending} = delivery} ->
        deliver(delivery)

      {:ok, _non_pending} ->
        :ok

      {:error, error} ->
        if AshError.not_found?(error), do: :ok, else: {:error, :delivery_read_failed}
    end
  end

  defp deliver(delivery) do
    case MediaUpload.upload(delivery.audiobook_id, delivery.marked_positions_ms) do
      {:ok, uploaded} -> build_create_payload(delivery, uploaded)
      {:error, code} -> fail_before_create(delivery, code)
    end
  end

  # The media pipeline is shared with the append orchestrator through
  # MediaUpload. What remains here is delivery-specific: bounding the
  # title, building the create payload and enriching it with the cover.
  defp build_create_payload(delivery, uploaded) do
    with {:ok, title} <- destination_title(uploaded.title),
         :ok <- create_capacity(uploaded),
         {:ok, payload} <- playlist_payload(title, payload_parts(uploaded, title)),
         {:ok, cover_token} <- playlist_stage_token(uploaded),
         enriched = cover_enriched_payload(delivery, cover_token, payload),
         {:ok, write_token} <- playlist_stage_token(uploaded) do
      claim_and_create(delivery, %{token: write_token, title: title, payload: enriched})
    else
      {:error, code} -> fail_before_create(delivery, code)
    end
  end

  # Whole-book media already carries the token it always used. Marked media
  # deliberately carries none: after possibly lengthy encoding and polling,
  # the playlist stage obtains fresh-enough credentials again before cover
  # work and again immediately before the create claim.
  defp playlist_stage_token(%{token: token}) when is_binary(token), do: {:ok, token}
  defp playlist_stage_token(_marked_upload), do: AccessToken.fetch_for_api()

  # The saved cover is best-effort enrichment of the one playlist create.
  # Only an available owned cover is uploaded; every other outcome or upload
  # failure is one bounded warning and the audio-only payload goes out
  # unchanged. The original cover URL is never read or fetched here, a skip
  # never re-enters the audio flow, and nothing of it is stored or shown.
  defp cover_enriched_payload(delivery, token, payload) do
    case cover_upload_url(delivery, token) do
      {:ok, media_url} ->
        put_in(payload["metadata"]["cover"], %{"imageL" => media_url})

      {:error, reason} ->
        Logger.warning("event=yoto_delivery_cover_skipped id=#{delivery.id} reason=#{reason}")

        payload
    end
  end

  defp cover_upload_url(delivery, token) do
    case read_cover(delivery.audiobook_id) do
      {:ok, %{outcome: :available, bytes: bytes, media_type: media_type}}
      when is_binary(bytes) and is_binary(media_type) ->
        Client.upload_cover(token, bytes, media_type)

      {:ok, %{outcome: :no_cover}} ->
        {:error, :no_cover}

      {:ok, %{outcome: outcome}} when outcome in [:not_found, :unavailable] ->
        {:error, :cover_unavailable}

      # A cover read shape outside the documented outcomes — such as an
      # available outcome missing its bytes or media type — degrades to the
      # same audio-only delivery rather than raising the delivery away.
      {:ok, %{outcome: _unexpected}} ->
        {:error, :cover_unavailable}

      {:error, _action_error} ->
        {:error, :cover_unavailable}
    end
  end

  # Tests supply a cover-read stub through the process dictionary: a drained
  # job runs in the test process, like the client's request and clock seams.
  # Production always reads the trusted library state.
  defp read_cover(audiobook_id) do
    case Process.get({__MODULE__, :cover_read}) do
      nil -> Library.cover_read(audiobook_id)
      cover_read when is_function(cover_read, 1) -> cover_read.(audiobook_id)
    end
  end

  # Media pipeline helpers extracted to MediaUpload — shared with the
  # append orchestrator. The delivery-specific cover read remains here
  # because only delivery enriches the create payload.

  # SQL counts code points, while String operations in Elixir usually count
  # grapheme clusters. The hard limit therefore accounts for the code points of
  # each whole grapheme, so a combining sequence is never split.
  defp destination_title(title) do
    trimmed = String.trim(title)

    cond do
      trimmed == "" ->
        {:error, :invalid_playlist}

      codepoint_length(trimmed) <= @title_length ->
        {:ok, trimmed}

      true ->
        bounded_title(trimmed)
    end
  end

  defp bounded_title(title) do
    {prefix, _next_grapheme} = title_prefix(String.graphemes(title), @title_length)
    candidate = prefix |> Enum.join() |> String.trim()

    if candidate == "" do
      {:error, :invalid_playlist}
    else
      {:ok, candidate}
    end
  end

  defp title_prefix(graphemes, limit), do: title_prefix(graphemes, limit, 0, [])

  defp title_prefix([grapheme | rest], limit, used, acc) do
    width = codepoint_length(grapheme)

    if used + width <= limit do
      title_prefix(rest, limit, used + width, [grapheme | acc])
    else
      {Enum.reverse(acc), grapheme}
    end
  end

  defp title_prefix([], _limit, _used, acc), do: {Enum.reverse(acc), nil}

  defp codepoint_length(text), do: text |> String.codepoints() |> length()

  # Whole-book delivery preserves the original contract: the bounded book
  # title is both chapter and track title. Marked parts already carry their
  # delivery titles (`Introduction`, `Chapter N`) and must not be renamed.
  defp payload_parts(%{media: media, parts: [part]}, title) when is_map(media) do
    [%{part | title: title}]
  end

  defp payload_parts(%{parts: parts}, _title), do: parts

  # Whole-book keeps its pre-existing create contract: one already
  # validated track and no new playlist-capacity gate. Marked creates start
  # from empty capacity and count every generated occurrence before the one
  # playlist write; over-capacity is its own actionable refusal.
  defp create_capacity(%{media: media}) when is_map(media), do: :ok

  defp create_capacity(%{parts: parts}) do
    media = Enum.map(parts, & &1.media)
    empty = %Projection.Measurement{}

    case Projection.fits_many?(empty, media) do
      :ok -> :ok
      {:error, :target_full} -> {:error, :marked_chapters_do_not_fit}
      {:error, :invalid_media} -> {:error, :invalid_media}
    end
  end

  defp playlist_payload(title, parts) when is_list(parts) and parts != [] do
    chapters =
      parts
      |> Enum.with_index(1)
      |> Enum.map(fn {part, index} -> create_chapter(part, index) end)

    {:ok,
     %{
       "title" => title,
       "content" => %{"chapters" => chapters},
       "metadata" => %{"media" => Projection.unique_media(chapters)}
     }}
  end

  defp create_chapter(part, index) do
    media = part.media
    index_string = Integer.to_string(index)
    key = String.pad_leading(index_string, 2, "0")

    track = %{
      "key" => "01",
      "title" => part.title,
      "trackUrl" => "yoto:#" <> media.transcoded_sha256,
      "duration" => media.duration,
      "fileSize" => media.fileSize,
      "channels" => media.channels,
      "format" => media.format,
      "type" => "audio",
      "overlayLabel" => index_string,
      "uid" => "",
      "display" => nil
    }

    %{
      "key" => key,
      "title" => part.title,
      "tracks" => [track],
      "display" => %{"icon16x16" => nil},
      "defaultTrackDisplay" => nil,
      "defaultTrackAmbient" => nil,
      "duration" => media.duration,
      "fileSize" => media.fileSize
    }
  end

  defp claim_and_create(delivery, prepared) do
    case Yoto.claim_delivery_creation(delivery) do
      {:ok, claimed} -> create_once(claimed, prepared)
      {:error, _lost_claim} -> :ok
    end
  end

  defp create_once(claimed, prepared) do
    case Client.create_playlist(prepared.token, prepared.payload) do
      {:ok, card_id} -> complete_delivery(claimed, card_id, prepared.title)
      {:error, :ambiguous} -> mark_unknown(claimed)
    end
  end

  defp complete_delivery(claimed, card_id, title) do
    case Yoto.complete_delivery(claimed, card_id, title) do
      {:ok, _delivered} ->
        :ok

      {:error, _completion_failed} ->
        mark_unknown(claimed)
    end
  end

  defp mark_unknown(claimed) do
    case Yoto.mark_delivery_unknown(claimed) do
      {:ok, _unknown} -> :ok
      {:error, _unknown_not_committed} -> :ok
    end
  end

  defp fail_before_create(delivery, code) do
    case Yoto.fail_pending_delivery(delivery, code) do
      {:ok, _failed} -> :ok
      {:error, _failure_not_committed} -> :ok
    end
  end
end
