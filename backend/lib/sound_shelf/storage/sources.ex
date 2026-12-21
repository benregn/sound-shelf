defmodule SoundShelf.Storage.Sources do
  @moduledoc """
  Internal upload staging, source, reservation and cover machinery for the storage namespace.

  This module owns the intake lifecycle from reservation through source
  attempts, upload copying, finished-source resolution and supplied covers. It
  is not part of the public storage facade.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Storage.Cover
  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

  require Logger

  @source_prefix ".source-"
  @source_name ~r/^\.source-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  # Allocation retry caps are compile-time guard constants. This source-attempt
  # bound is independent of Publication's candidate-attempt bound, even though both are five.
  @attempt_attempts 5
  @default_limit 1_073_741_824
  @copy_chunk_bytes 65_536

  def reserve_audiobook(metadata, opts \\ [])

  def reserve_audiobook(%{author: author, title: title}, opts) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root, _limit} <- options(opts),
         {:ok, author, title} <- PrivateTree.labels(author, title, ""),
         :ok <- PrivateTree.ensure_root(root, stat_fun),
         {:ok, reserved} <- reserve(root, author, title, stat_fun) do
      {:ok, reserved.reference}
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def reserve_audiobook(_metadata, _opts), do: {:error, :invalid_metadata_labels}

  def discard_reservation(reservation, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reservation),
         :ok <- PrivateTree.validate_root(root, stat_fun) do
      book_path = Path.join(root, directory)
      PrivateTree.discard_empty_book(book_path, identity, directory, stat_fun)
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  def allocate_source_attempt(reservation, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)
    chmod_fun = Keyword.get(opts, :source_chmod_fun, &File.chmod/2)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reservation),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         {:ok, name, attempt_path} <- create_source_directory(book_path, 0, chmod_fun),
         :ok <- sync_source_allocation(attempt_path, book_path) do
      {:ok,
       %SourceAttempt{
         audiobook_id: identity,
         storage_directory: directory,
         source_directory: directory <> "/" <> name,
         absolute_directory: attempt_path
       }}
    end
  end

  def finish_source_attempt(attempt, format, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name} <- source_attempt_parts(attempt),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- PrivateTree.trusted_regular_file(source, stat_fun),
         :ok <- File.chmod(source, 0o600),
         :ok <- PrivateTree.regular_private_file(source, stat_fun),
         {:ok, media} <- Audio.probe(source, Keyword.get(opts, :probe, [])),
         :ok <- validate_source_media(media, format),
         :ok <- PrivateTree.sync_file(source),
         :ok <- PrivateTree.sync_directory_check(sync_fun, attempt_path) do
      {:ok,
       %Source{
         audiobook_id: identity,
         storage_directory: directory,
         source_path: directory <> "/" <> name <> "/source." <> extension
       }}
    end
  end

  def resolve_source(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name, extension} <- source_reference_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- PrivateTree.regular_private_file(source, stat_fun) do
      {:ok, source}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  def discard_source_attempt(attempt, format, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, name} <- source_cleanup_parts(attempt, extension),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           attempt_path
           |> Path.join("source." <> extension)
           |> PrivateTree.remove_known_file(stat_fun) do
      PrivateTree.remove_attempt_directory(attempt_path, book_path)
    end
  end

  def stage_upload(upload, metadata, opts \\ [])

  def stage_upload(%{path: input, filename: filename}, %{author: author, title: title}, opts) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root, limit} <- options(opts),
         {:ok, format} <- submitted_format(filename),
         {:ok, input} <- validate_input(input, stat_fun),
         {:ok, author, title} <- PrivateTree.labels(author, title, format.extension),
         :ok <- PrivateTree.ensure_root(root, stat_fun),
         {:ok, reservation} <- reserve(root, author, title, stat_fun) do
      stage_reserved(input, reservation, format, limit, opts, stat_fun)
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def stage_upload(_upload, _metadata, _opts), do: {:error, :invalid_upload}

  def store_cover(reference, bytes, content_type, opts \\ [])

  def store_cover(reference, bytes, content_type, opts)
      when is_binary(bytes) and content_type in ["image/jpeg", "image/png"] do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         extension = if(content_type == "image/jpeg", do: "jpg", else: "png"),
         relative = directory <> "/cover." <> extension,
         path = Path.join(root, relative),
         :ok <- publish_cover_exclusive(book_path, path, bytes),
         :ok <- PrivateTree.regular_private_file(path, stat_fun),
         :ok <- PrivateTree.sync_directory(book_path) do
      {:ok, %Cover{audiobook_id: identity, storage_directory: directory, cover_path: relative}}
    else
      _storage_error -> {:error, :cover_store_failed}
    end
  end

  def store_cover(_reference, _bytes, _content_type, _opts), do: {:error, :cover_store_failed}

  def resolve_cover(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         {:ok, cover_path} <- cover_reference_parts(reference, directory),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         path = Path.join(root, cover_path),
         :ok <- PrivateTree.regular_private_file(path, stat_fun) do
      {:ok, path}
    else
      _invalid -> {:error, :cover_unavailable}
    end
  end

  defp cover_reference_parts(%Cover{cover_path: path}, directory)
       when path == directory <> "/cover.jpg" or path == directory <> "/cover.png",
       do: {:ok, path}

  defp cover_reference_parts(_reference, _directory), do: {:error, :invalid_reference}

  defp publish_cover_exclusive(directory, path, bytes) do
    temporary = Path.join(directory, ".cover-" <> Ecto.UUID.generate())

    case File.open(temporary, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        try do
          with :ok <- IO.binwrite(file, bytes),
               :ok <- File.chmod(temporary, 0o600),
               :ok <- :file.sync(file),
               :ok <- File.close(file) do
            File.ln(temporary, path)
          end
        after
          File.close(file)
          File.rm(temporary)
        end

      {:error, _open_error} ->
        {:error, :cover_store_failed}
    end
  end

  defp options(opts) do
    config = Application.get_env(:sound_shelf, SoundShelf.Storage, [])

    limit =
      Keyword.get(opts, :max_upload_bytes, Keyword.get(config, :max_upload_bytes, @default_limit))

    if not is_integer(limit) or limit <= 0 do
      {:error, :invalid_limit}
    else
      case PrivateTree.storage_root(opts) do
        {:ok, root} -> {:ok, root, limit}
        error -> error
      end
    end
  end

  defp submitted_format(filename) when is_binary(filename) do
    if valid_submitted_filename?(filename) do
      Audio.format_for_path(filename)
    else
      {:error, :invalid_filename}
    end
  end

  defp submitted_format(_filename), do: {:error, :invalid_filename}

  defp valid_submitted_filename?(filename) do
    String.valid?(filename) and filename != "" and
      not String.contains?(filename, ["/", "\\", <<0>>]) and
      not Regex.match?(~r/[\x00-\x1F\x7F]/u, filename) and
      Path.basename(filename) == filename
  end

  defp validate_input(path, stat_fun) when is_binary(path) do
    with true <- Path.type(path) == :absolute,
         :ok <-
           path |> Path.expand() |> Path.dirname() |> PrivateTree.safe_path_components(stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == PrivateTree.current_uid() do
      {:ok, Path.expand(path)}
    else
      _invalid_result -> {:error, :invalid_upload}
    end
  end

  defp validate_input(_path, _stat_fun), do: {:error, :invalid_upload}

  defp reserve(root, author, title, stat_fun) do
    author_path = Path.join(root, author)

    with :ok <- ensure_author_directory(author_path, stat_fun) do
      reserve_book(root, author_path, author, title, 0, stat_fun)
    end
  end

  defp ensure_author_directory(path, stat_fun) do
    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok -> path |> Path.dirname() |> PrivateTree.sync_directory()
          error -> error
        end

      {:error, :eexist} ->
        PrivateTree.verify_private_directory(path, stat_fun)

      error ->
        error
    end
  end

  defp reserve_book(_root, _author_path, _author, _title, 100, _stat_fun),
    do: {:error, :reservation_exhausted}

  defp reserve_book(root, author_path, author, title, attempt, stat_fun) do
    suffix = if attempt == 0, do: "", else: " (#{attempt})"
    available = PrivateTree.max_component_bytes() - byte_size(suffix)
    book = PrivateTree.truncate_utf8(title, available) <> suffix
    directory = author <> "/" <> book
    book_path = Path.join(root, directory)

    case File.mkdir(book_path) do
      :ok ->
        id = Ash.UUIDv7.generate()
        reference = %{audiobook_id: id, storage_directory: directory}

        with :ok <- File.chmod(book_path, 0o700),
             :ok <- PrivateTree.sync_directory(author_path),
             :ok <- PrivateTree.write_marker(book_path, id, directory),
             :ok <- PrivateTree.sync_directory(book_path) do
          {:ok, %{author_path: author_path, book_path: book_path, reference: reference}}
        else
          error ->
            _cleanup_result = PrivateTree.discard_empty_book(book_path, id, directory, stat_fun)
            error
        end

      {:error, :eexist} ->
        reserve_book(root, author_path, author, title, attempt + 1, stat_fun)

      error ->
        error
    end
  end

  defp stage_reserved(input, reserved, format, limit, opts, stat_fun) do
    reservation = reserved.reference

    case allocate_source_attempt(reservation, opts) do
      {:ok, attempt} ->
        stage_source_attempt(input, reserved, attempt, format, limit, opts, stat_fun)

      {:error, reason} ->
        cleanup_failed_stage(reservation, nil, nil, reason, opts)
    end
  end

  defp stage_source_attempt(input, reserved, attempt, format, limit, opts, stat_fun) do
    source_format = upload_source_format(format)
    source = Path.join(attempt.absolute_directory, "source" <> format.extension)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    result =
      with :ok <- copy_upload(input, source, limit, stat_fun, opts),
           {:ok, reference} <- finish_source_attempt(attempt, source_format, opts),
           :ok <- PrivateTree.sync_directory_check(sync_fun, reserved.book_path),
           :ok <- PrivateTree.sync_directory_check(sync_fun, reserved.author_path),
           :ok <- PrivateTree.sync_directory_check(sync_fun, Path.dirname(reserved.author_path)) do
        {:ok, reference}
      end

    case result do
      {:ok, _reference} = success ->
        success

      {:error, reason} ->
        cleanup_failed_stage(reserved.reference, attempt, source_format, reason, opts)
    end
  end

  defp upload_source_format(%{extension: ".mp3"}), do: :mp3
  defp upload_source_format(%{extension: ".m4a"}), do: :m4a

  defp cleanup_failed_stage(reservation, attempt, format, reason, opts) do
    source_cleanup =
      if attempt do
        discard_source_attempt(attempt, format, opts)
      else
        :ok
      end

    reservation_cleanup = discard_reservation(reservation, opts)

    if source_cleanup != :ok or reservation_cleanup != :ok do
      Logger.warning(
        "upload_staging_cleanup_failed event=upload_staging_cleanup_failed id=#{reservation.audiobook_id} operation=discard reason=#{safe_reason(reason)}"
      )
    end

    {:error, safe_reason(reason)}
  end

  defp copy_upload(input, destination, limit, stat_fun, opts) do
    with :ok <- PrivateTree.trusted_regular_file(input, stat_fun),
         {:ok, source} <- File.open(input, [:read, :binary]) do
      result =
        case File.open(destination, [:write, :binary, :exclusive]) do
          {:ok, target} ->
            copy_to_open_file(source, target, destination, limit, stat_fun, opts)

          _open_error ->
            {:error, :copy_failed}
        end

      source_close_fun = Keyword.get(opts, :copy_source_close_fun, &File.close/1)
      source_close_result = source_close_fun.(source)

      case {result, source_close_result} do
        {{:error, reason}, _close_result} -> {:error, reason}
        {:ok, :ok} -> :ok
        {:ok, _close_result} -> {:error, :copy_failed}
      end
    else
      _invalid_result -> {:error, :copy_failed}
    end
  end

  defp copy_to_open_file(source, target, destination, limit, stat_fun, opts) do
    read_fun = Keyword.get(opts, :copy_read_fun, &IO.binread/2)
    write_fun = Keyword.get(opts, :copy_write_fun, &IO.binwrite/2)
    sync_fun = Keyword.get(opts, :copy_sync_fun, &:file.sync/1)
    target_close_fun = Keyword.get(opts, :copy_target_close_fun, &File.close/1)

    copy_result =
      with :ok <- File.chmod(destination, 0o600),
           :ok <- stream_copy(source, target, limit, 0, read_fun, write_fun) do
        copy_sync(sync_fun, target)
      end

    target_close_result = target_close_fun.(target)

    case {copy_result, target_close_result} do
      {{:error, :upload_too_large}, _close_result} ->
        {:error, :upload_too_large}

      {{:error, :empty_upload}, _close_result} ->
        {:error, :empty_upload}

      {{:error, :sync_failed}, _close_result} ->
        {:error, :sync_failed}

      {{:error, _reason}, _close_result} ->
        {:error, :copy_failed}

      {:ok, :ok} ->
        with :ok <- PrivateTree.sync_file(destination),
             :ok <- PrivateTree.regular_private_file(destination, stat_fun) do
          :ok
        else
          {:error, :sync_failed} -> {:error, :sync_failed}
          _invalid_result -> {:error, :copy_failed}
        end

      {:ok, _close_result} ->
        {:error, :copy_failed}
    end
  end

  defp copy_sync(sync_fun, target) do
    case sync_fun.(target) do
      :ok -> :ok
      _sync_error -> {:error, :sync_failed}
    end
  end

  defp stream_copy(source, target, limit, copied, read_fun, write_fun) do
    case read_fun.(source, min(@copy_chunk_bytes, limit - copied + 1)) do
      bytes when is_binary(bytes) and copied + byte_size(bytes) <= limit ->
        case write_fun.(target, bytes) do
          :ok ->
            stream_copy(source, target, limit, copied + byte_size(bytes), read_fun, write_fun)

          _write_error ->
            {:error, :copy_failed}
        end

      bytes when is_binary(bytes) ->
        {:error, :upload_too_large}

      :eof ->
        if copied > 0, do: :ok, else: {:error, :empty_upload}

      _read_error ->
        {:error, :copy_failed}
    end
  end

  defp safe_reason(reason)
       when reason in [
              :invalid_limit,
              :storage_not_configured,
              :unsafe_storage_root,
              :unsupported_format,
              :invalid_filename,
              :invalid_upload,
              :invalid_metadata_labels,
              :upload_too_large,
              :empty_upload,
              :invalid_media,
              :sync_failed,
              :copy_failed,
              :reservation_exhausted
            ],
       do: reason

  defp safe_reason(_reason), do: :staging_failed

  def source_attempt_parts(%SourceAttempt{source_directory: source_directory} = attempt)
      when is_binary(source_directory) do
    with {:ok, identity, directory} <- PrivateTree.reservation_parts(attempt),
         {:ok, name} <- generated_source_name(directory, source_directory) do
      {:ok, identity, directory, name}
    end
  end

  def source_attempt_parts(_attempt), do: {:error, :invalid_reference}

  def source_reference_parts(%Source{source_path: source_path} = reference)
      when is_binary(source_path) do
    with {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
         [relative_directory, basename] <-
           source_path
           |> String.replace_prefix(directory <> "/", "")
           |> String.split("/"),
         true <- String.starts_with?(source_path, directory <> "/"),
         {:ok, name} <- generated_source_name(directory, directory <> "/" <> relative_directory),
         extension when extension in ["mp3", "m4a"] <- source_basename_extension(basename) do
      {:ok, identity, directory, name, extension}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  def source_reference_parts(_reference), do: {:error, :invalid_reference}

  def generated_source_name(directory, source_directory) do
    with name when is_binary(name) <-
           String.replace_prefix(source_directory, directory <> "/", ""),
         true <- name != source_directory,
         true <- Regex.match?(@source_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The finished source and the unfinished allocation are the only two source
  # lifecycle descriptors, and both are typed structs.
  def source_cleanup_parts(%Source{} = reference, extension) do
    case source_reference_parts(reference) do
      {:ok, identity, directory, name, ^extension} -> {:ok, identity, directory, name}
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  def source_cleanup_parts(%SourceAttempt{} = attempt, _extension),
    do: source_attempt_parts(attempt)

  def source_cleanup_parts(_attempt, _extension), do: {:error, :invalid_reference}

  def source_extension(:mp3), do: {:ok, "mp3"}
  def source_extension(:m4a), do: {:ok, "m4a"}
  def source_extension(_format), do: {:error, :invalid_format}

  def source_basename_extension("source.mp3"), do: "mp3"
  def source_basename_extension("source.m4a"), do: "m4a"
  def source_basename_extension(_basename), do: nil

  def validate_source_media(%{codec: "mp3", container: "mp3"}, :mp3), do: :ok
  def validate_source_media(%{codec: "aac", container: "mov"}, :m4a), do: :ok
  def validate_source_media(_media, _format), do: {:error, :invalid_media}

  def create_source_directory(_book_path, attempt, _chmod_fun)
      when attempt >= @attempt_attempts,
      do: {:error, :source_allocation_failed}

  def create_source_directory(book_path, attempt, chmod_fun) do
    name = @source_prefix <> Ash.UUIDv7.generate()
    path = Path.join(book_path, name)

    case File.mkdir(path) do
      :ok ->
        case chmod_fun.(path, 0o700) do
          :ok ->
            {:ok, name, path}

          _chmod_error ->
            _cleanup_result = File.rmdir(path)
            {:error, :source_allocation_failed}
        end

      {:error, :eexist} ->
        create_source_directory(book_path, attempt + 1, chmod_fun)

      _mkdir_error ->
        {:error, :source_allocation_failed}
    end
  end

  def sync_source_allocation(attempt_path, book_path) do
    case PrivateTree.sync_directory(book_path) do
      :ok ->
        :ok

      _sync_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :source_allocation_failed}
    end
  end
end
