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
  alias SoundShelf.Storage
  alias SoundShelf.Yoto.AccessToken
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.MediaLimits

  require Logger

  @max_size_bytes 100_000_000
  @hash_chunk_bytes 1_048_576

  @type uploaded :: %{
          media: Client.media(),
          token: String.t(),
          title: String.t(),
          size: pos_integer()
        }

  @type failure ::
          :master_unavailable
          | :too_large
          | :invalid_media
          | :unknown_duration
          | :too_long
          | :reconnect_required
          | :connection_unavailable
          | :upload_failed
          | :transcode_failed
          | :transcode_timeout

  @doc """
  Uploads the owned master of one audiobook through the Yoto transcode
  pipeline.

  Returns the validated transcode media, the access token, the audiobook
  title, and the master byte size. Every failure is a bounded safe code.
  """
  @spec upload(String.t()) :: {:ok, uploaded()} | {:error, failure()}
  def upload(audiobook_id) when is_binary(audiobook_id) do
    with {:ok, master} <- fetch_master(audiobook_id) do
      stable_upload(master)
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
      {:ok, %{media: media, token: token, title: master.title, size: size}}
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
    Logger.warning("event=yoto_media_upload_failed code=#{code} reason=#{bounded}")
    {:error, code}
  end
end
