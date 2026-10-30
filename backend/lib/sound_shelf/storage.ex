defmodule SoundShelf.Storage do
  @moduledoc """
  Owns durable local recording reservations beneath a private storage root.

  References contain only server-generated identity and relative paths. Resolve
  them against the current root and revalidate the private owner marker before
  accessing the source.

  Candidate preparation happens in a private, exclusively created attempt
  directory beneath the same owned reservation. The attempt holds one fixed
  candidate path — candidate.mp3 for an MP3 source, candidate.m4a for M4A —
  that starts absent, so an encoder can refuse to overwrite. Ordinary cleanup
  removes only that candidate and its empty attempt directory; the source is
  never removed here.
  """

  alias SoundShelf.Media.Probe
  alias SoundShelf.Media.UploadFormats

  require Logger

  @owner_file ".sound-shelf-owner"
  @max_component_bytes 180
  @max_relative_bytes 1024
  @default_limit 1_073_741_824
  @copy_chunk_bytes 65_536
  @attempt_prefix ".attempt-"
  @source_prefix ".source-"
  @attempt_attempts 5
  @attempt_name ~r/^\.attempt-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @source_name ~r/^\.source-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

  @doc "Reserves a private audiobook directory before a source format is known."
  def reserve_audiobook(metadata, opts \\ [])

  def reserve_audiobook(%{author: author, title: title}, opts) do
    stat_fun = stat_fun(opts)

    with {:ok, root, _limit} <- options(opts),
         {:ok, author, title} <- labels(author, title, ""),
         :ok <- ensure_root(root, stat_fun),
         {:ok, reserved} <- reserve(root, author, title, stat_fun) do
      {:ok, reserved.reference}
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def reserve_audiobook(_metadata, _opts), do: {:error, :invalid_metadata_labels}

  @doc "Discards only an owned, otherwise-empty reservation."
  def discard_reservation(reservation, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reservation),
         :ok <- validate_root(root, stat_fun) do
      book_path = Path.join(root, directory)
      discard_empty_book(book_path, identity, directory, stat_fun)
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  @doc "Allocates a private source-attempt directory beneath an owned reservation."
  def allocate_source_attempt(reservation, opts \\ []) do
    stat_fun = stat_fun(opts)
    chmod_fun = Keyword.get(opts, :source_chmod_fun, &File.chmod/2)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory} <- reservation_parts(reservation),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         {:ok, name, attempt_path} <- create_source_directory(book_path, 0, chmod_fun),
         :ok <- sync_source_allocation(attempt_path, book_path) do
      {:ok,
       %{
         audiobook_id: identity,
         storage_directory: directory,
         source_directory: directory <> "/" <> name,
         absolute_directory: attempt_path
       }}
    end
  end

  @doc "Validates and completes a fixed-name MP3 or M4A source attempt."
  def finish_source_attempt(attempt, format, opts \\ []) do
    stat_fun = stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name} <- source_attempt_parts(attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- trusted_regular_file(source, stat_fun),
         :ok <- File.chmod(source, 0o600),
         :ok <- regular_private_file(source, stat_fun),
         {:ok, media} <- Probe.probe(source, Keyword.get(opts, :probe, [])),
         :ok <- validate_source_media(media, format),
         :ok <- sync_file(source),
         :ok <- sync_directory_check(sync_fun, attempt_path) do
      {:ok,
       %{
         audiobook_id: identity,
         storage_directory: directory,
         source_path: directory <> "/" <> name <> "/source." <> extension
       }}
    end
  end

  @doc """
  Creates the private scratch file of a source attempt.

  The scratch is created exclusively inside the owned attempt directory, so a
  file that already exists is never adopted and never overwritten. The
  returned handle carries the absolute path, the open file and the identity
  of the created file, so a later cleanup removes exactly this file and
  nothing else.

  The caller closes the file and hands the handle to
  `discard_source_scratch/3`.
  """
  @spec create_source_scratch(map(), String.t(), keyword()) ::
          {:ok, map()} | {:error, atom()}
  def create_source_scratch(attempt, basename, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, path} <- scratch_path(attempt, basename, opts, stat_fun) do
      open_scratch_file(path, stat_fun)
    end
  end

  @doc """
  Removes the scratch file of a source attempt when it is still that file.

  The attempt boundary is checked again before the file is removed, and the
  identity of the created file has to match, so a file that replaced the
  scratch is left alone instead of being removed. A scratch that was never
  created is never removed either: the caller only holds a handle for a file
  this module created.
  """
  @spec discard_source_scratch(map(), map(), keyword()) :: :ok | {:error, atom()}
  def discard_source_scratch(attempt, scratch, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, path} <- scratch_path(attempt, scratch.name, opts, stat_fun),
         true <- path == scratch.path,
         :ok <- same_identity(path, scratch.identity, stat_fun) do
      remove_scratch_file(path, stat_fun)
    else
      false -> {:error, :scratch_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  # A scratch that is already gone is nothing to remove.
  defp remove_scratch_file(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :regular}} -> remove_owned_file(path, stat_fun)
      _invalid_stat -> {:error, :cleanup_failed}
    end
  end

  # The scratch always lives inside the owned attempt directory, and the
  # ownership of that directory is checked again for every access.
  defp scratch_path(attempt, basename, opts, stat_fun) do
    with {:ok, identity, directory, name} <- source_attempt_parts(attempt),
         {:ok, root} <- storage_root(opts),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         true <- valid_scratch_name?(basename) do
      {:ok, Path.join(attempt_path, basename)}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp valid_scratch_name?(name) when is_binary(name) do
    name != "" and
      Path.basename(name) == name and
      not String.contains?(name, ["/", "\\", <<0>>]) and
      Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, name)
  end

  defp valid_scratch_name?(_name), do: false

  defp open_scratch_file(path, stat_fun) do
    case File.open(path, [:write, :binary, :exclusive]) do
      {:ok, file} -> harden_scratch(path, file, stat_fun)
      _open_error -> {:error, :scratch_failed}
    end
  end

  # The identity is taken before the permissions are hardened, so a file that
  # replaced the scratch in between is never removed.
  defp harden_scratch(path, file, stat_fun) do
    case file_identity(path, stat_fun) do
      {:ok, identity} ->
        case File.chmod(path, 0o600) do
          :ok -> {:ok, %{path: path, file: file, identity: identity, name: Path.basename(path)}}
          _chmod_error -> refuse_scratch(path, identity, file, stat_fun)
        end

      {:error, reason} ->
        _closed = close_quietly(file)
        {:error, reason}
    end
  end

  defp refuse_scratch(path, identity, file, stat_fun) do
    _closed = close_quietly(file)
    _removed = remove_identity(path, identity, stat_fun)
    {:error, :scratch_failed}
  end

  defp file_identity(path, stat_fun) do
    case stat_fun.(path) do
      {:ok, %File.Stat{type: :regular, major_device: device, inode: inode}} ->
        {:ok, {device, inode}}

      _invalid_stat ->
        {:error, :scratch_failed}
    end
  end

  defp same_identity(path, identity, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} ->
        :ok

      {:ok, %File.Stat{type: :regular, major_device: device, inode: inode}} ->
        if {device, inode} == identity, do: :ok, else: {:error, :scratch_changed}

      _invalid_stat ->
        {:error, :scratch_changed}
    end
  end

  defp remove_identity(path, identity, stat_fun) do
    case file_identity(path, stat_fun) do
      {:ok, ^identity} -> remove_owned_file(path, stat_fun)
      _other -> :ok
    end
  end

  defp close_quietly(file) do
    File.close(file)
    :ok
  rescue
    _error -> :ok
  end

  @doc """
  Removes the attempt directory of a source attempt when it holds no file.

  A source that this application did not create is never removed, so an
  attempt that holds an unexpected file keeps its directory and reports the
  refusal. The attempt boundary is checked again before the removal.
  """
  @spec discard_empty_source_attempt(map(), keyword()) :: :ok | {:error, atom()}
  def discard_empty_source_attempt(attempt, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name} <- source_attempt_parts(attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_attempt_directory(attempt_path, stat_fun) do
      remove_empty_directory(attempt_path, book_path)
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  defp remove_empty_directory(attempt_path, book_path) do
    case File.ls(attempt_path) do
      {:ok, []} -> remove_attempt_directory(attempt_path, book_path)
      {:ok, _files} -> {:error, :unexpected_files}
      {:error, :enoent} -> :ok
      _invalid_result -> {:error, :cleanup_failed}
    end
  end

  @doc "Resolves and revalidates an owned local source under the supplied root."
  def resolve_source(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name, extension} <- source_reference_parts(reference),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_private_directory(attempt_path, stat_fun),
         source = Path.join(attempt_path, "source." <> extension),
         :ok <- regular_private_file(source, stat_fun) do
      {:ok, source}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  @doc "Removes only the declared source and its now-empty attempt directory."
  def discard_source_attempt(attempt, format, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, extension} <- source_extension(format),
         {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, name} <- source_cleanup_parts(attempt, extension),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_attempt_directory(attempt_path, stat_fun),
         :ok <- remove_known_file(Path.join(attempt_path, "source." <> extension), stat_fun) do
      remove_attempt_directory(attempt_path, book_path)
    end
  end

  def stage_upload(upload, metadata, opts \\ [])

  def stage_upload(%{path: input, filename: filename}, %{author: author, title: title}, opts) do
    stat_fun = stat_fun(opts)

    with {:ok, root, limit} <- options(opts),
         {:ok, format} <- submitted_format(filename),
         {:ok, input} <- validate_input(input, stat_fun),
         {:ok, author, title} <- labels(author, title, format.extension),
         :ok <- ensure_root(root, stat_fun),
         {:ok, reservation} <- reserve(root, author, title, stat_fun) do
      stage_reserved(input, reservation, format, limit, opts, stat_fun)
    else
      {:error, reason} -> {:error, safe_reason(reason)}
      _unexpected_result -> {:error, :staging_failed}
    end
  end

  def stage_upload(_upload, _metadata, _opts), do: {:error, :invalid_upload}

  @doc """
  Allocates a private, exclusively created attempt directory beneath the owned
  reservation and returns its fixed, absent candidate path.

  The returned map carries the owned identity of the reservation, the relative
  attempt directory and candidate reference, and the absolute candidate path
  for the encoder. The fixed candidate name keeps the source's format:
  candidate.mp3 or candidate.m4a. No caller-supplied output path or flag is
  accepted.
  """
  @spec allocate_candidate_attempt(map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def allocate_candidate_attempt(reference, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, _name, extension} <- source_reference_parts(reference),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         basename = candidate_basename(extension),
         {:ok, name, attempt_path} <- open_attempt(book_path, basename, stat_fun) do
      {:ok,
       %{
         audiobook_id: identity,
         storage_directory: directory,
         source_path: reference.source_path,
         attempt_directory: directory <> "/" <> name,
         candidate_path: Path.join(attempt_path, basename),
         candidate_reference: directory <> "/" <> name <> "/" <> basename
       }}
    end
  end

  @doc """
  Removes only this attempt's known candidate and its empty attempt directory.

  Unexpected files are left alone and keep the attempt directory in place.
  The source and every other reservation are never touched. The result
  is a safe reason, so a caller can keep its primary error when cleanup fails.
  """
  @spec discard_candidate_attempt(map(), keyword()) :: :ok | {:error, atom()}
  def discard_candidate_attempt(attempt, opts \\ []) do
    stat_fun = stat_fun(opts)

    with {:ok, root} <- storage_root(opts),
         {:ok, identity, directory, _source_name, extension} <- source_reference_parts(attempt),
         {:ok, name} <- attempt_name(directory, attempt),
         :ok <- validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           remove_known_file(Path.join(attempt_path, candidate_basename(extension)), stat_fun) do
      remove_attempt_directory(attempt_path, book_path)
    end
  end

  # The per-call stat function is an internal test seam; production always uses lstat.
  defp stat_fun(opts), do: Keyword.get(opts, :stat_fun, &File.lstat/1)

  defp options(opts) do
    config = Application.get_env(:sound_shelf, __MODULE__, [])

    limit =
      Keyword.get(opts, :max_upload_bytes, Keyword.get(config, :max_upload_bytes, @default_limit))

    if not is_integer(limit) or limit <= 0 do
      {:error, :invalid_limit}
    else
      case storage_root(opts) do
        {:ok, root} -> {:ok, root, limit}
        error -> error
      end
    end
  end

  defp storage_root(opts) do
    config = Application.get_env(:sound_shelf, __MODULE__, [])
    root = Keyword.get(opts, :root, Keyword.get(config, :root))

    if is_binary(root) and Path.type(root) == :absolute do
      {:ok, Path.expand(root)}
    else
      {:error, :storage_not_configured}
    end
  end

  defp submitted_format(filename) when is_binary(filename) do
    if valid_submitted_filename?(filename) do
      UploadFormats.for_path(filename)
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
         :ok <- path |> Path.expand() |> Path.dirname() |> safe_path_components(stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid() do
      {:ok, Path.expand(path)}
    else
      _invalid_result -> {:error, :invalid_upload}
    end
  end

  defp validate_input(_path, _stat_fun), do: {:error, :invalid_upload}

  defp labels(author, title, extension) do
    with {:ok, author} <- sanitize_component(author),
         {:ok, title} <- sanitize_component(title),
         true <-
           byte_size(author) + byte_size(title) + byte_size(extension) + 64 <= @max_relative_bytes do
      {:ok, author, title}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  defp sanitize_component(value) when is_binary(value) do
    with true <- String.valid?(value),
         normalized <- :unicode.characters_to_nfc_binary(value),
         cleaned <-
           normalized
           |> String.replace(~r/[\\\/\x00-\x1F\x7F]/u, " ")
           |> String.replace(~r/\s+/u, " ")
           |> String.trim()
           |> String.trim_trailing(".")
           |> String.trim_trailing(" "),
         cleaned <- String.trim_leading(cleaned, "."),
         cleaned <- String.trim(cleaned),
         true <- cleaned not in ["", ".", "..", @owner_file, ".upload.mp3", ".upload.m4a"],
         clipped <- truncate_utf8(cleaned, @max_component_bytes),
         clipped <- clipped |> String.trim() |> String.trim_trailing("."),
         true <- clipped not in ["", ".", ".."] do
      {:ok, clipped}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  rescue
    _exception -> {:error, :invalid_metadata_labels}
  end

  defp sanitize_component(_value), do: {:error, :invalid_metadata_labels}

  defp truncate_utf8(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate_utf8(value, max_bytes) do
    value
    |> String.graphemes()
    |> Enum.reduce_while(<<>>, fn grapheme, acc ->
      if byte_size(acc) + byte_size(grapheme) <= max_bytes do
        {:cont, acc <> grapheme}
      else
        {:halt, acc}
      end
    end)
  end

  defp ensure_root(root, stat_fun) do
    case stat_fun.(root) do
      {:ok, %File.Stat{type: :directory}} ->
        validate_root(root, stat_fun)

      {:error, :enoent} ->
        with :ok <- safe_path_components(Path.dirname(root), stat_fun),
             :ok <- File.mkdir_p(root),
             :ok <- File.chmod(root, 0o700),
             :ok <- validate_root(root, stat_fun) do
          sync_directory(Path.dirname(root))
        end

      _invalid_stat ->
        {:error, :unsafe_storage_root}
    end
  end

  defp validate_root(root, stat_fun) do
    with true <- Path.type(root) == :absolute,
         false <- under_static?(root),
         :ok <- safe_path_components(root, stat_fun),
         {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(root),
         true <- private_mode?(mode),
         true <- uid == current_uid() do
      :ok
    else
      _invalid_result -> {:error, :unsafe_storage_root}
    end
  end

  defp under_static?(root) do
    static = Application.app_dir(:sound_shelf, "priv/static")
    relative = Path.relative_to(root, static)
    relative == "." or (relative != root and not String.starts_with?(relative, "../"))
  end

  # Sticky ancestors are trusted only when root-owned; other ancestors must be
  # app/root-owned and writable only by their owner.
  defp safe_path_components(path, stat_fun) do
    application_uid = current_uid()

    result =
      path
      |> Path.expand()
      |> Path.split()
      |> Enum.reduce_while("", fn component, parent ->
        current = if parent == "", do: component, else: Path.join(parent, component)

        case inspect_directory(current, stat_fun, application_uid) do
          :ok -> {:cont, current}
          error -> {:halt, error}
        end
      end)

    case result do
      {:error, _reason} -> {:error, :unsafe_path}
      _path -> :ok
    end
  end

  defp inspect_directory(path, stat_fun, application_uid) do
    with {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- trusted_directory?(mode, uid, application_uid) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_path}
    end
  end

  defp trusted_directory?(mode, uid, application_uid) do
    owner_writable = Bitwise.band(mode, 0o200) != 0
    group_or_other_write = Bitwise.band(mode, 0o022) != 0
    sticky = Bitwise.band(mode, 0o1000) != 0
    root_owned_sticky = uid == 0 and sticky
    trusted_owner = uid == application_uid or uid == 0

    (trusted_owner and not sticky and not group_or_other_write and owner_writable) or
      root_owned_sticky
  end

  defp private_mode?(mode), do: Bitwise.band(mode, 0o077) == 0

  defp current_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> uid |> String.trim() |> String.to_integer()
      _failed_command -> -1
    end
  end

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
          :ok -> sync_directory(Path.dirname(path))
          error -> error
        end

      {:error, :eexist} ->
        verify_private_directory(path, stat_fun)

      error ->
        error
    end
  end

  defp reserve_book(_root, _author_path, _author, _title, 100, _stat_fun),
    do: {:error, :reservation_exhausted}

  defp reserve_book(root, author_path, author, title, attempt, stat_fun) do
    suffix = if attempt == 0, do: "", else: " (#{attempt})"
    available = @max_component_bytes - byte_size(suffix)
    book = truncate_utf8(title, available) <> suffix
    directory = author <> "/" <> book
    book_path = Path.join(root, directory)

    case File.mkdir(book_path) do
      :ok ->
        id = Ash.UUIDv7.generate()
        reference = %{audiobook_id: id, storage_directory: directory}

        with :ok <- File.chmod(book_path, 0o700),
             :ok <- sync_directory(author_path),
             :ok <- write_marker(book_path, id, directory),
             :ok <- sync_directory(book_path) do
          {:ok, %{author_path: author_path, book_path: book_path, reference: reference}}
        else
          error ->
            _cleanup_result = discard_empty_book(book_path, id, directory, stat_fun)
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
    sync_fun = Keyword.get(opts, :sync_directory_fun, &sync_directory/1)

    result =
      with :ok <- copy_upload(input, source, limit, stat_fun, opts),
           {:ok, reference} <- finish_source_attempt(attempt, source_format, opts),
           :ok <- sync_directory_check(sync_fun, reserved.book_path),
           :ok <- sync_directory_check(sync_fun, reserved.author_path),
           :ok <- sync_directory_check(sync_fun, Path.dirname(reserved.author_path)) do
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
    with :ok <- trusted_regular_file(input, stat_fun),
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
        with :ok <- sync_file(destination),
             :ok <- regular_private_file(destination, stat_fun) do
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

  defp sync_directory_check(sync_fun, path) do
    case sync_fun.(path) do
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

  defp trusted_regular_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid() do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  defp regular_private_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  defp sync_file(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        sync_result = :file.sync(file)
        close_result = File.close(file)

        case {sync_result, close_result} do
          {:ok, :ok} -> :ok
          _failed_result -> {:error, :sync_failed}
        end

      _open_error ->
        {:error, :sync_failed}
    end
  end

  defp verify_private_directory(path, stat_fun) do
    with {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_directory}
    end
  end

  defp write_marker(book_path, identity, directory) do
    marker = Path.join(book_path, @owner_file)

    contents =
      Jason.encode!(%{
        version: 2,
        audiobook_id: identity,
        storage_directory: directory
      })

    case File.open(marker, [:write, :binary, :exclusive]) do
      {:ok, file} ->
        write_result = with :ok <- IO.binwrite(file, contents), do: :file.sync(file)
        close_result = File.close(file)

        with :ok <- write_result,
             :ok <- close_result,
             :ok <- File.chmod(marker, 0o600),
             :ok <- sync_file(marker) do
          :ok
        else
          _failed_result -> {:error, :marker_failed}
        end

      _open_error ->
        {:error, :marker_failed}
    end
  end

  defp reservation_parts(%{audiobook_id: identity, storage_directory: directory})
       when is_binary(identity) and is_binary(directory) do
    with true <- uuid_v7?(identity),
         [author, book] <- String.split(directory, "/"),
         true <- author not in ["", ".", ".."] and book not in ["", ".", ".."],
         true <- byte_size(directory) <= @max_relative_bytes do
      {:ok, identity, directory}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp reservation_parts(_reference), do: {:error, :invalid_reference}

  defp source_attempt_parts(%{source_directory: source_directory} = attempt)
       when is_binary(source_directory) do
    with {:ok, identity, directory} <- reservation_parts(attempt),
         {:ok, name} <- generated_source_name(directory, source_directory) do
      {:ok, identity, directory, name}
    end
  end

  defp source_attempt_parts(_attempt), do: {:error, :invalid_reference}

  defp source_reference_parts(%{source_path: source_path} = reference)
       when is_binary(source_path) do
    with {:ok, identity, directory} <- reservation_parts(reference),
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

  defp source_reference_parts(_reference), do: {:error, :invalid_reference}

  defp generated_source_name(directory, source_directory) do
    with name when is_binary(name) <-
           String.replace_prefix(source_directory, directory <> "/", ""),
         true <- name != source_directory,
         true <- Regex.match?(@source_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp source_cleanup_parts(%{source_path: _source_path} = reference, extension) do
    case source_reference_parts(reference) do
      {:ok, identity, directory, name, ^extension} -> {:ok, identity, directory, name}
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp source_cleanup_parts(attempt, _extension), do: source_attempt_parts(attempt)

  defp source_extension(:mp3), do: {:ok, "mp3"}
  defp source_extension(:m4a), do: {:ok, "m4a"}
  defp source_extension(_format), do: {:error, :invalid_format}

  defp source_basename_extension("source.mp3"), do: "mp3"
  defp source_basename_extension("source.m4a"), do: "m4a"
  defp source_basename_extension(_basename), do: nil

  defp validate_source_media(%{codec: "mp3", container: "mp3"}, :mp3), do: :ok
  defp validate_source_media(%{codec: "aac", container: "mov"}, :m4a), do: :ok
  defp validate_source_media(_media, _format), do: {:error, :invalid_media}

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  defp validate_owned_book(book_path, identity, directory, stat_fun) do
    marker_path = Path.join(book_path, @owner_file)

    with :ok <- safe_path_components(book_path, stat_fun),
         :ok <- verify_private_directory(book_path, stat_fun),
         {:ok, %File.Stat{type: :regular, mode: mode, uid: uid}} <-
           stat_fun.(marker_path),
         true <- uid == current_uid() and private_mode?(mode),
         {:ok, contents} <- File.read(marker_path),
         {:ok, marker} <- Jason.decode(contents),
         true <-
           marker == %{
             "version" => 2,
             "audiobook_id" => identity,
             "storage_directory" => directory
           } do
      :ok
    else
      _invalid_result -> {:error, :not_owned}
    end
  end

  defp only_owner_marker?(book_path) do
    case File.ls(book_path) do
      {:ok, [@owner_file]} -> :ok
      _unexpected_result -> {:error, :unexpected_files}
    end
  end

  defp remove_marker(book_path, identity, directory, stat_fun) do
    case validate_owned_book(book_path, identity, directory, stat_fun) do
      :ok -> book_path |> Path.join(@owner_file) |> File.rm()
      error -> error
    end
  end

  defp discard_empty_book(book_path, identity, directory, stat_fun) do
    with :ok <- validate_owned_book(book_path, identity, directory, stat_fun),
         :ok <- only_owner_marker?(book_path),
         :ok <- remove_marker(book_path, identity, directory, stat_fun),
         :ok <- File.rmdir(book_path),
         :ok <- sync_directory(Path.dirname(book_path)) do
      :ok
    else
      {:error, :enoent} -> :ok
      _invalid_result -> {:error, :not_owned}
    end
  end

  defp create_source_directory(_book_path, attempt, _chmod_fun)
       when attempt >= @attempt_attempts,
       do: {:error, :source_allocation_failed}

  defp create_source_directory(book_path, attempt, chmod_fun) do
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

  defp sync_source_allocation(attempt_path, book_path) do
    case sync_directory(book_path) do
      :ok ->
        :ok

      _sync_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :source_allocation_failed}
    end
  end

  defp open_attempt(book_path, basename, stat_fun) do
    case create_attempt_directory(book_path, 0) do
      {:ok, name, attempt_path} ->
        ready_attempt(name, attempt_path, book_path, basename, stat_fun)

      error ->
        error
    end
  end

  defp ready_attempt(name, attempt_path, book_path, basename, stat_fun) do
    with :ok <- sync_directory(book_path),
         true <- absent_candidate?(attempt_path, basename, stat_fun) do
      {:ok, name, attempt_path}
    else
      _allocation_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :candidate_allocation_failed}
    end
  end

  # The fixed candidate name always follows the validated source extension.
  defp candidate_basename(extension), do: "candidate." <> extension

  defp create_attempt_directory(_book_path, attempt) when attempt >= @attempt_attempts,
    do: {:error, :candidate_allocation_failed}

  defp create_attempt_directory(book_path, attempt) do
    name = @attempt_prefix <> Ash.UUIDv7.generate()
    path = Path.join(book_path, name)

    case File.mkdir(path) do
      :ok ->
        case File.chmod(path, 0o700) do
          :ok -> {:ok, name, path}
          _chmod_error -> {:error, :candidate_allocation_failed}
        end

      {:error, :eexist} ->
        create_attempt_directory(book_path, attempt + 1)

      _mkdir_error ->
        {:error, :candidate_allocation_failed}
    end
  end

  defp absent_candidate?(attempt_path, basename, stat_fun) do
    candidate_path = Path.join(attempt_path, basename)

    case stat_fun.(candidate_path) do
      {:error, :enoent} -> true
      _existing_or_invalid -> false
    end
  end

  defp attempt_name(directory, attempt) do
    with true <- is_map(attempt),
         relative when is_binary(relative) <- Map.get(attempt, :attempt_directory),
         name when is_binary(name) <- String.replace_prefix(relative, directory <> "/", ""),
         true <- name != relative,
         true <- Regex.match?(@attempt_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  defp verify_attempt_directory(attempt_path, stat_fun) do
    case stat_fun.(attempt_path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :directory}} -> verify_private_directory(attempt_path, stat_fun)
      _invalid_stat -> {:error, :unsafe_directory}
    end
  end

  # The private attempt directory protects the candidate, so removal needs an
  # owned regular file rather than a private mode of its own.
  defp remove_known_file(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :regular}} -> remove_owned_file(path, stat_fun)
      _invalid_stat -> {:error, :cleanup_failed}
    end
  end

  defp remove_owned_file(path, stat_fun) do
    case trusted_regular_file(path, stat_fun) do
      :ok ->
        case File.rm(path) do
          :ok -> :ok
          _remove_error -> {:error, :cleanup_failed}
        end

      _unsafe_file ->
        {:error, :cleanup_failed}
    end
  end

  defp remove_attempt_directory(attempt_path, book_path) do
    case File.rmdir(attempt_path) do
      :ok ->
        case sync_directory(book_path) do
          :ok -> :ok
          _sync_error -> {:error, :cleanup_failed}
        end

      {:error, :enoent} ->
        :ok

      {:error, reason} when reason in [:eexist, :enotempty] ->
        {:error, :unexpected_files}

      _remove_error ->
        {:error, :cleanup_failed}
    end
  end

  defp sync_directory(path) do
    # OTP's :directory open mode exposes a directory descriptor for fsync;
    # Elixir's File API has no equivalent directory-handle operation.
    case path |> String.to_charlist() |> :file.open([:read, :directory]) do
      {:ok, descriptor} ->
        sync_result = :file.sync(descriptor)
        close_result = :file.close(descriptor)

        case {sync_result, close_result} do
          {:ok, :ok} -> :ok
          _failed_result -> {:error, :sync_failed}
        end

      _open_error ->
        {:error, :sync_failed}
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
end
