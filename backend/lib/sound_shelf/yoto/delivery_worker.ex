defmodule SoundShelf.Yoto.DeliveryWorker do
  @moduledoc """
  Delivers one accepted audiobook through Yoto's upload and playlist flow.

  The job carries only the delivery ID. The worker re-reads that row and the
  owned ready master, hashes and streams the unchanged file, validates the
  provider's transcode result, and only then uses the atomic `pending ->
  creating` transition as the single playlist-create dispatch guard. A lost
  create reply or local association write records `unknown` when that guarded
  update commits; otherwise `creating` remains intact. Neither state can be
  retried or replayed into another create.

  Media reads, hashing, sleeps and HTTP stay outside database transactions.
  The worker never probes, converts or writes the master, and it stores no
  token, signed URL, path or provider response on the delivery row.
  """

  use Oban.Worker, queue: :yoto, max_attempts: 1

  alias SoundShelf.AshError
  alias SoundShelf.Library
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client

  require Logger

  @max_size_bytes 100_000_000
  @hash_chunk_bytes 1_048_576
  @title_length 140
  @worker_timeout_ms 45 * 60 * 1_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => delivery_id} = args})
      when is_binary(delivery_id) and map_size(args) == 1 do
    if valid_uuid?(delivery_id) do
      perform_delivery(delivery_id)
    else
      {:error, :invalid_arguments}
    end
  end

  def perform(%Oban.Job{}), do: {:error, :invalid_arguments}

  @impl Oban.Worker
  def timeout(%Oban.Job{}), do: @worker_timeout_ms

  defp perform_delivery(delivery_id) do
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
    case prepare_delivery(delivery) do
      {:ok, prepared} -> claim_and_create(delivery, prepared)
      {:error, code} -> fail_before_create(delivery, code)
    end
  end

  defp prepare_delivery(delivery) do
    with {:ok, master} <- master(delivery.audiobook_id),
         {:ok, checksum} <- master_checksum(master.path, master.size),
         {:ok, token} <- access_token(),
         {:ok, upload} <- request_upload(token, checksum, master.filename),
         :ok <- put_master(upload, master),
         {:ok, media} <- await_transcode(token, upload.upload_id),
         {:ok, title} <- destination_title(master.title),
         {:ok, payload} <- playlist_payload(title, media) do
      enriched = cover_enriched_payload(delivery, token, payload)
      {:ok, %{token: token, title: title, payload: enriched}}
    end
  end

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

  defp master(audiobook_id) do
    with {:ok, %{outcome: :available, path: path, filename: filename, media_type: media_type}} <-
           Library.master_download(audiobook_id),
         {:ok, title} <- audiobook_title(audiobook_id),
         {:ok, size} <- master_size(path) do
      {:ok, %{path: path, filename: filename, media_type: media_type, title: title, size: size}}
    else
      {:ok, _unavailable_download} -> {:error, :master_unavailable}
      {:error, code} -> {:error, code}
    end
  end

  defp audiobook_title(audiobook_id) do
    case Library.get_audiobook(audiobook_id) do
      {:ok, %{title: title}} when is_binary(title) -> {:ok, title}
      _unavailable -> {:error, :master_unavailable}
    end
  end

  defp master_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} when is_integer(size) and size > @max_size_bytes ->
        {:error, :too_large}

      {:ok, %{size: size}} when is_integer(size) and size > 0 ->
        {:ok, size}

      _unavailable ->
        {:error, :master_unavailable}
    end
  end

  defp master_checksum(path, size) do
    case File.open(path, [:read, :binary, :raw]) do
      {:ok, file} ->
        result = hash_exact(file, :crypto.hash_init(:sha256), size)
        close_result = File.close(file)

        case {result, close_result} do
          {{:ok, checksum}, :ok} -> {:ok, checksum}
          _unreadable_or_changed -> {:error, :master_unavailable}
        end

      {:error, _reason} ->
        {:error, :master_unavailable}
    end
  end

  defp hash_exact(file, state, remaining) when remaining > 0 do
    case :file.read(file, min(@hash_chunk_bytes, remaining)) do
      {:ok, data} when is_binary(data) and byte_size(data) > 0 and byte_size(data) <= remaining ->
        hash_exact(file, :crypto.hash_update(state, data), remaining - byte_size(data))

      {:ok, _short_or_empty} ->
        {:error, :short_file}

      :eof ->
        {:error, :short_file}

      {:error, _reason} ->
        {:error, :read_failed}
    end
  end

  defp hash_exact(file, state, 0) do
    case :file.read(file, 1) do
      :eof -> {:ok, state |> :crypto.hash_final() |> Base.encode16(case: :lower)}
      {:ok, _extra} -> {:error, :oversized_file}
      {:error, _reason} -> {:error, :read_failed}
    end
  end

  defp access_token do
    case AccessToken.fetch() do
      {:ok, token} -> {:ok, token}
      {:error, :reconnect_required} -> {:error, :reconnect_required}
      {:error, :unavailable} -> {:error, :connection_unavailable}
    end
  end

  defp request_upload(token, checksum, filename) do
    case Client.request_upload(token, checksum, filename) do
      {:ok, upload} -> {:ok, upload}
      {:error, _reason} -> {:error, :upload_failed}
    end
  end

  defp put_master(%{upload_url: nil}, _master), do: :ok

  defp put_master(%{upload_url: upload_url}, master) when is_binary(upload_url) do
    case Client.put_master(upload_url, master.path, master.media_type, master.size) do
      :ok -> :ok
      {:error, _reason} -> {:error, :upload_failed}
    end
  end

  defp await_transcode(token, upload_id) do
    case Client.await_transcode(token, upload_id) do
      {:ok, media} -> {:ok, media}
      {:error, :transcode_timeout} -> {:error, :transcode_timeout}
      {:error, _reason} -> {:error, :transcode_failed}
    end
  end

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

  defp playlist_payload(title, media) do
    track = %{
      "key" => "01",
      "title" => title,
      "trackUrl" => "yoto:#" <> media.transcoded_sha256,
      "duration" => media.duration,
      "fileSize" => media.fileSize,
      "channels" => media.channels,
      "format" => media.format,
      "type" => "audio",
      "overlayLabel" => "1",
      "uid" => "",
      "display" => nil
    }

    chapter = %{
      "key" => "01",
      "title" => title,
      "tracks" => [track],
      "display" => %{"icon16x16" => nil},
      "defaultTrackDisplay" => nil,
      "defaultTrackAmbient" => nil,
      "duration" => media.duration,
      "fileSize" => media.fileSize
    }

    {:ok,
     %{
       "title" => title,
       "content" => %{"chapters" => [chapter]},
       "metadata" => %{
         "media" => %{"duration" => media.duration, "fileSize" => media.fileSize}
       }
     }}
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
      {:ok, delivered} ->
        notify(delivered)

      {:error, _completion_failed} ->
        mark_unknown(claimed)
    end
  end

  defp mark_unknown(claimed) do
    case Yoto.mark_delivery_unknown(claimed) do
      {:ok, unknown} -> notify(unknown)
      {:error, _unknown_not_committed} -> :ok
    end
  end

  defp fail_before_create(delivery, code) do
    case Yoto.fail_pending_delivery(delivery, code) do
      {:ok, failed} -> notify(failed)
      {:error, _failure_not_committed} -> :ok
    end
  end

  defp notify(delivery) do
    # The write already committed. The announcement is only a hint, so a
    # transient publication failure never turns the completed delivery
    # transition into a worker failure.
    case Yoto.notify_delivery_changed(delivery.audiobook_id) do
      :ok -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp valid_uuid?(value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))
end
