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

  Media reads, hashing, sleeps and HTTP stay outside database transactions.
  The runner never probes, converts or writes the master, and it stores no
  token, signed URL, path or provider response on the delivery row. It is a
  plain module so this orchestration can be tested without Oban job mechanics.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Library
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client

  require Logger

  @max_size_bytes 100_000_000
  @hash_chunk_bytes 1_048_576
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
    case prepare_delivery(delivery) do
      {:ok, prepared} -> claim_and_create(delivery, prepared)
      {:error, code} -> fail_before_create(delivery, code)
    end
  end

  defp prepare_delivery(delivery) do
    with {:ok, master} <- master(delivery.audiobook_id),
         {:ok, master} <- stable_master_view(master) do
      # The link is filesystem state beyond this process, so the release is
      # an `after` like the cover remux cleanup: a crash must not depend on
      # the error path being reached. A link leaked by a hard kill is one
      # extra private name for the master's inode.
      try do
        prepare_stable_delivery(delivery, master)
      after
        release_stable_view(master.path)
      end
    end
  end

  defp prepare_stable_delivery(delivery, master) do
    with {:ok, checksum} <- master_checksum(master.path, master.size),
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

  # The stable view is one private hard link of the master inside the
  # master's own directory — the same filesystem by construction. The size
  # check runs on the link, so the checksum and the upload below describe
  # exactly the version the provider is told about. The name carries its
  # creation time because the link shares the master's inode: the inode's
  # modification time is the master's age, never the view's, so the name is
  # the only durable record of when the view was created.
  defp stable_master_view(master) do
    timestamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%dT%H%M%SZ")

    view =
      master.path
      |> Path.dirname()
      |> Path.join(".send-view-" <> timestamp <> "-" <> Ecto.UUID.generate())

    with :ok <- link_master_view(master.path, view),
         {:ok, size} <- master_size(view) do
      {:ok, master |> Map.put(:path, view) |> Map.put(:size, size)}
    else
      {:error, code} ->
        File.rm(view)
        {:error, code}
    end
  end

  defp link_master_view(master_path, view) do
    case File.ln(master_path, view) do
      :ok -> :ok
      {:error, _reason} -> {:error, :master_unavailable}
    end
  end

  defp release_stable_view(view) do
    File.rm(view)
    :ok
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
         {:ok, title} <- audiobook_title(audiobook_id) do
      {:ok, %{path: path, filename: filename, media_type: media_type, title: title}}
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
      {:error, reason} -> collapsed(reason, :upload_failed)
    end
  end

  defp put_master(%{upload_url: nil}, _master), do: :ok

  defp put_master(%{upload_url: upload_url}, master) when is_binary(upload_url) do
    case Client.put_master(upload_url, master.path, master.media_type, master.size) do
      :ok -> :ok
      {:error, reason} -> collapsed(reason, :upload_failed)
    end
  end

  defp await_transcode(token, upload_id) do
    case Client.await_transcode(token, upload_id) do
      {:ok, media} -> {:ok, media}
      {:error, :transcode_timeout} -> {:error, :transcode_timeout}
      {:error, reason} -> collapsed(reason, :transcode_failed)
    end
  end

  # The stored failure code stays collapsed and safe, but the bounded
  # fine-grained reason atom is the only evidence a post-hoc operator
  # investigation has: outbound responses are never logged or stored.
  defp collapsed(reason, code) do
    bounded = if is_atom(reason), do: reason, else: :unclassified
    Logger.warning("event=yoto_delivery_step_failed code=#{code} reason=#{bounded}")
    {:error, code}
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
