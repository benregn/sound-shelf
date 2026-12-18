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

  alias SoundShelf.Library
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client

  @max_size_bytes 100_000_000
  @hash_chunk_bytes 1_048_576
  @title_length 140
  @word_boundary_window 40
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
        if not_found?(error), do: :ok, else: {:error, :delivery_read_failed}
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
      {:ok, %{token: token, title: title, payload: payload}}
    end
  end

  defp master(audiobook_id) do
    with {:ok, %{outcome: :available, path: path, filename: filename, media_type: media_type}} <-
           master_download(audiobook_id),
         {:ok, title} <- audiobook_title(audiobook_id),
         {:ok, size} <- master_size(path) do
      {:ok, %{path: path, filename: filename, media_type: media_type, title: title, size: size}}
    else
      {:ok, _unavailable_download} -> {:error, :master_unavailable}
      {:error, code} -> {:error, code}
    end
  end

  # Tests drain the worker in-process and use this process-local seam to point
  # the same read-only action at an isolated storage root. Production jobs get
  # no process value and therefore use the configured storage root.
  defp master_download(audiobook_id) do
    case Process.get({__MODULE__, :storage_root}) do
      root when is_binary(root) ->
        Library.master_download(audiobook_id, %{}, private_arguments: %{storage_root: root})

      _configured_root ->
        Library.master_download(audiobook_id)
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
      {:ok, %{size: size}} when is_integer(size) and size > 0 and size <= @max_size_bytes ->
        {:ok, size}

      _unavailable_or_oversized ->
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
  # each whole grapheme, so a combining sequence is never split. When the cut
  # would land inside a word and a blank occurs near the boundary, the title is
  # shortened at that blank instead; otherwise the whole-grapheme prefix is used.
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
    {prefix, next_grapheme} = title_prefix(String.graphemes(title), @title_length)
    hard_title = join_title_prefix(prefix)
    candidate = word_boundary_title(prefix, next_grapheme, hard_title)
    candidate = String.trim(candidate)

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
      title_prefix(rest, limit, used + width, [{grapheme, used} | acc])
    else
      {Enum.reverse(acc), grapheme}
    end
  end

  defp title_prefix([], _limit, _used, acc), do: {Enum.reverse(acc), nil}

  defp join_title_prefix(prefix) do
    Enum.map_join(prefix, "", &elem(&1, 0))
  end

  defp word_boundary_title(prefix, next_grapheme, hard_title) do
    if blank_grapheme?(next_grapheme) do
      String.trim_trailing(hard_title)
    else
      case blank_boundary(prefix) do
        nil -> hard_title
        boundary -> prefix_title_before(prefix, boundary)
      end
    end
  end

  defp blank_boundary(prefix) do
    cutoff = @title_length - @word_boundary_window

    prefix
    |> Enum.filter(fn {grapheme, position} ->
      blank_grapheme?(grapheme) and position > 0 and position >= cutoff
    end)
    |> Enum.map(&elem(&1, 1))
    |> List.last()
  end

  defp prefix_title_before(prefix, boundary) do
    prefix
    |> Enum.take_while(fn {_grapheme, position} -> position < boundary end)
    |> join_title_prefix()
    |> String.trim_trailing()
  end

  defp blank_grapheme?(nil), do: false
  defp blank_grapheme?(grapheme), do: String.trim(grapheme) == ""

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
    :ok = Yoto.notify_delivery_changed(delivery.audiobook_id)
    :ok
  end

  defp valid_uuid?(value) do
    case Ecto.UUID.cast(value) do
      {:ok, _uuid} -> true
      :error -> false
    end
  end

  defp not_found?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))
  end

  defp not_found?(_error), do: false
end
