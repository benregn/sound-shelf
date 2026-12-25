defmodule SoundShelf.Yoto.MediaUpload do
  @moduledoc """
  The shared media upload pipeline for Yoto writes.

  Both delivery and append orchestrators need the same sequence: fetch the
  owned ready master, probe, hash and stream one stable view of it, and
  validate the provider's transcode result. This module owns that pipeline
  so neither orchestrator duplicates it.

  The size check, source probe, checksum and upload all read one private
  hard link of the master in the master's own directory. A chapter write
  replaces the master path atomically, so without the stable view a
  replacement between acceptance and the upload could hash one version and
  upload another — or upload a source whose duration was never validated.

  Media reads, hashing and HTTP stay outside database transactions. No token,
  signed URL, path or provider response is ever persisted.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Media.YotoTracks
  alias SoundShelf.Storage
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.MarkedChapters
  alias SoundShelf.Yoto.MediaLimits

  require Logger

  @max_size_bytes 100_000_000
  @hash_chunk_bytes 1_048_576
  @marked_budget_ms 40 * 60 * 1_000

  @type part :: %{title: String.t(), media: Client.media()}

  @type uploaded :: %{
          media: Client.media() | nil,
          token: String.t() | nil,
          title: String.t(),
          size: pos_integer() | nil,
          parts: [part()]
        }

  @type failure ::
          :master_unavailable
          | :too_large
          | :invalid_media
          | :unknown_duration
          | :reconnect_required
          | :connection_unavailable
          | :upload_failed
          | :transcode_failed
          | :transcode_timeout
          | :no_chapter_marks
          | :chapter_conflict
          | :marked_chapters_do_not_fit
          | :chapter_audio_failed

  @doc """
  Uploads the owned master of one audiobook through the Yoto transcode
  pipeline.

  Returns the validated transcode media, the access token, the audiobook
  title, and the master byte size. Every failure is a bounded safe code.
  """
  @spec upload(String.t(), [non_neg_integer()] | nil, keyword()) ::
          {:ok, uploaded()} | {:error, failure()}
  def upload(audiobook_id, marked_positions_ms \\ nil, opts \\ []) when is_binary(audiobook_id) do
    with {:ok, master} <- fetch_master(audiobook_id) do
      if marked_positions_ms == nil do
        stable_upload(master)
      else
        marked_upload(master, marked_positions_ms, opts)
      end
    end
  end

  defp fetch_master(audiobook_id) do
    with {:ok,
          %{
            outcome: :available,
            path: path,
            reference: reference,
            filename: filename,
            media_type: media_type
          }} <- Library.master_download(audiobook_id),
         {:ok, title} <- audiobook_title(audiobook_id) do
      {:ok,
       %{
         audiobook_id: audiobook_id,
         reference: reference,
         path: path,
         filename: filename,
         media_type: media_type,
         title: title
       }}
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

  # The storage bracket owns the view's creation and release: the checksum,
  # the upload and everything downstream read exactly the one consistent
  # version it names. An acquisition failure is the same unavailable master
  # it has always been.
  defp stable_upload(master) do
    case Storage.with_stable_view(
           master.reference,
           &upload_stable_version(%{master | path: &1})
         ) do
      {:error, reason}
      when reason in [
             :master_missing,
             :not_owned,
             :unsafe_file,
             :unsafe_storage_root,
             :invalid_reference,
             :view_failed
           ] ->
        {:error, :master_unavailable}

      result ->
        result
    end
  end

  defp upload_stable_version(master) do
    with {:ok, size} <- master_size(master.path),
         :ok <- master_media(master.path, master.filename),
         master = Map.put(master, :size, size),
         {:ok, checksum} <- master_checksum(master.path, size),
         {:ok, token} <- access_token(),
         {:ok, upload} <- request_upload(token, checksum, master.filename),
         :ok <- put_master(upload, master),
         {:ok, media} <- await_transcode(token, upload.upload_id) do
      part = %{title: master.title, media: media}
      {:ok, %{media: media, token: token, title: master.title, size: size, parts: [part]}}
    end
  end

  # The marked media stage owns one monotonic budget across local encoding,
  # signed PUTs, refreshes and transcode polling. The shared stable bracket
  # stays open for every part, so even a master replacement between parts
  # cannot change the inode they are cut from.
  defp marked_upload(master, positions, opts) do
    # The zero-or-positive budget override is a trusted internal test seam;
    # production callers receive the fixed forty-minute ceiling.
    default_budget = Process.get({__MODULE__, :marked_budget_ms}, @marked_budget_ms)
    budget = Keyword.get(opts, :marked_budget_ms, default_budget)
    deadline = System.monotonic_time(:millisecond) + budget

    MarkedChapters.with_stable(
      master.audiobook_id,
      positions,
      opts,
      &upload_parts(master, &1, deadline, opts)
    )
  end

  defp upload_parts(master, stable, deadline, opts) do
    result =
      Enum.reduce_while(stable.intervals, {:ok, []}, fn interval, {:ok, parts} ->
        case upload_part(master, stable, interval, deadline, opts) do
          {:ok, media} -> {:cont, {:ok, [%{title: interval.title, media: media} | parts]}}
          {:error, code} -> {:halt, {:error, code}}
        end
      end)

    case result do
      {:ok, parts} ->
        {:ok,
         %{
           media: nil,
           token: nil,
           title: master.title,
           size: nil,
           parts: Enum.reverse(parts)
         }}

      error ->
        error
    end
  end

  defp upload_part(master, stable, interval, deadline, opts) do
    with {:ok, _remaining} <- remaining_budget(deadline, :chapter_audio_failed) do
      master.reference
      |> Storage.with_part_temporary(
        &produce_part(stable, &1, interval, deadline, opts),
        &consume_part(master, &1, &2, deadline),
        storage_options(opts)
      )
      |> part_storage_result()
    end
  end

  defp part_storage_result({:error, reason})
       when reason in [
              :master_missing,
              :not_owned,
              :unsafe_file,
              :unsafe_storage_root,
              :invalid_reference,
              :view_failed
            ],
       do: {:error, :master_unavailable}

  defp part_storage_result(result), do: result

  defp produce_part(stable, temporary, interval, deadline, opts) do
    with {:ok, remaining} <- remaining_budget(deadline, :chapter_audio_failed) do
      extraction_opts = Keyword.merge(opts, timeout: remaining, deadline_ms: deadline)

      case YotoTracks.extract(stable.path, stable.media, temporary, interval, extraction_opts) do
        {:ok, prepared} -> {:ok, prepared}
        {:error, _reason} -> {:error, :chapter_audio_failed}
      end
    end
  end

  defp consume_part(master, temporary, prepared, deadline) do
    with {:ok, checksum} <- part_checksum(temporary, prepared.size),
         {:ok, remaining} <- remaining_budget(deadline, :transcode_timeout),
         {:ok, token} <- access_token(min(30_000, remaining)),
         {:ok, remaining} <- remaining_budget(deadline, :transcode_timeout),
         {:ok, upload} <-
           request_upload(token, checksum, master.filename, timeout: min(30_000, remaining)),
         {:ok, remaining} <- remaining_budget(deadline, :transcode_timeout),
         :ok <-
           put_master(
             upload,
             %{path: temporary, media_type: master.media_type, size: prepared.size},
             timeout: min(10 * 60 * 1_000, remaining)
           ) do
      await_marked_transcode(token, upload.upload_id, deadline)
    end
  end

  defp part_checksum(path, size) do
    case master_checksum(path, size) do
      {:ok, checksum} -> {:ok, checksum}
      {:error, _reason} -> {:error, :chapter_audio_failed}
    end
  end

  defp await_marked_transcode(token, upload_id, deadline) do
    token_fetch = fn ->
      with {:ok, remaining} <- remaining_budget(deadline, :transcode_timeout) do
        access_token(min(30_000, remaining))
      end
    end

    case Client.await_transcode(token, upload_id,
           token_fetch: token_fetch,
           deadline_ms: deadline
         ) do
      {:ok, media} -> {:ok, media}
      {:error, :reconnect_required} -> {:error, :reconnect_required}
      {:error, :connection_unavailable} -> {:error, :connection_unavailable}
      {:error, :transcode_timeout} -> {:error, :transcode_timeout}
      {:error, reason} -> collapsed(reason, :transcode_failed)
    end
  end

  defp remaining_budget(deadline, code) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      {:ok, remaining}
    else
      {:error, code}
    end
  end

  defp storage_options(opts) do
    case Keyword.get(opts, :storage_root) do
      storage_root when is_binary(storage_root) -> [root: storage_root]
      _default -> []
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

  # The probe reads the stable view itself. Acceptance-time media facts are
  # not evidence about this version: the master may have been replaced after
  # acceptance, and this file is the exact bytes the upload below will send.
  defp master_media(path, filename) do
    case Audio.probe(path, format_path: filename) do
      {:ok, media} -> master_duration(media)
      {:error, _reason} -> {:error, :invalid_media}
    end
  end

  defp master_duration(media), do: MediaLimits.source_duration(media)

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

  defp access_token(timeout \\ nil) do
    opts = if is_integer(timeout) and timeout > 0, do: [timeout: timeout], else: []
    AccessToken.fetch_for_api(opts)
  end

  defp request_upload(token, checksum, filename, opts \\ []) do
    case Client.request_upload(token, checksum, filename, opts) do
      {:ok, upload} -> {:ok, upload}
      {:error, reason} -> collapsed(reason, :upload_failed)
    end
  end

  defp put_master(upload, master, opts \\ [])

  defp put_master(%{upload_url: nil}, _master, _opts), do: :ok

  defp put_master(%{upload_url: upload_url}, master, opts) when is_binary(upload_url) do
    case Client.put_master(upload_url, master.path, master.media_type, master.size, opts) do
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
    Logger.warning("event=yoto_media_upload_failed code=#{code} reason=#{bounded}")
    {:error, code}
  end
end
