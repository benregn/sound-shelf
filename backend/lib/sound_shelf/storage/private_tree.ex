defmodule SoundShelf.Storage.PrivateTree do
  @moduledoc """
  Internal filesystem, ownership and path-safety primitives for the storage namespace.

  This shared substrate validates roots, owner markers, safe labels, fsync
  ordering and trusted files for the deep storage modules. It is not part of
  the public storage facade.
  """

  @owner_file ".sound-shelf-owner"
  @max_component_bytes 180
  @max_relative_bytes 1024

  def owner_file, do: @owner_file

  def max_component_bytes, do: @max_component_bytes

  # The per-call stat function is an internal test seam; production always uses lstat.
  def stat_fun(opts), do: Keyword.get(opts, :stat_fun, &File.lstat/1)

  def storage_root(opts) do
    config = Application.get_env(:sound_shelf, SoundShelf.Storage, [])
    root = Keyword.get(opts, :root, Keyword.get(config, :root))

    if is_binary(root) and Path.type(root) == :absolute do
      {:ok, Path.expand(root)}
    else
      {:error, :storage_not_configured}
    end
  end

  def labels(author, title, extension) do
    with {:ok, author} <- sanitize_component(author),
         {:ok, title} <- sanitize_component(title),
         true <-
           byte_size(author) + byte_size(title) + byte_size(extension) + 64 <= @max_relative_bytes do
      {:ok, author, title}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  def sanitize_component(value) when is_binary(value) do
    with true <- String.valid?(value),
         normalized when is_binary(normalized) <-
           :unicode.characters_to_nfc_binary(value),
         cleaned <-
           normalized
           |> String.replace(~r/[\\\/\x00-\x1F\x7F]/u, " ")
           |> String.replace(~r/\s+/u, " ")
           |> String.trim()
           |> String.trim_trailing(".")
           |> String.trim_trailing(" "),
         cleaned <- String.replace(cleaned, ~r/^[\s.]+/u, ""),
         true <- cleaned not in ["", ".", "..", @owner_file, ".upload.mp3", ".upload.m4a"],
         clipped <- truncate_utf8(cleaned, @max_component_bytes),
         clipped <- clipped |> String.trim() |> String.trim_trailing("."),
         true <- clipped not in ["", ".", ".."] do
      {:ok, clipped}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  def sanitize_component(_value), do: {:error, :invalid_metadata_labels}

  def truncate_utf8(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  def truncate_utf8(value, max_bytes) do
    kept =
      value
      |> String.graphemes()
      |> Enum.reduce_while(0, fn grapheme, size ->
        next = size + byte_size(grapheme)
        if next <= max_bytes, do: {:cont, next}, else: {:halt, size}
      end)

    binary_part(value, 0, kept)
  end

  def ensure_root(root, stat_fun) do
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

  def validate_root(root, stat_fun) do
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
  def safe_path_components(path, stat_fun) do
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

  def private_mode?(mode), do: Bitwise.band(mode, 0o077) == 0

  # The UID the application runs under is fixed for the life of the VM — no
  # code switches privileges — so a parsed success is memoized for every
  # later check. A failed lookup stays fail-closed and is never cached.
  def current_uid do
    case :persistent_term.get({SoundShelf.Storage, :application_uid}, :unresolved) do
      :unresolved -> resolve_uid()
      uid -> uid
    end
  end

  defp resolve_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} ->
        parsed = uid |> String.trim() |> String.to_integer()
        :persistent_term.put({SoundShelf.Storage, :application_uid}, parsed)
        parsed

      _failed_command ->
        -1
    end
  end

  def sync_directory_check(sync_fun, path) do
    case sync_fun.(path) do
      :ok -> :ok
      _sync_error -> {:error, :sync_failed}
    end
  end

  def trusted_regular_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid() do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  def regular_private_file(path, stat_fun) do
    with :ok <- safe_path_components(Path.dirname(path), stat_fun),
         {:ok, %File.Stat{type: :regular, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_file}
    end
  end

  def sync_file(path) do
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

  def verify_private_directory(path, stat_fun) do
    with {:ok, %File.Stat{type: :directory, mode: mode, uid: uid}} <- stat_fun.(path),
         true <- uid == current_uid(),
         true <- private_mode?(mode) do
      :ok
    else
      _invalid_result -> {:error, :unsafe_directory}
    end
  end

  def write_marker(book_path, identity, directory) do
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

  def reservation_parts(%{audiobook_id: identity, storage_directory: directory})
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

  def reservation_parts(_reference), do: {:error, :invalid_reference}

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  def validate_owned_book(book_path, identity, directory, stat_fun) do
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

  def discard_empty_book(book_path, identity, directory, stat_fun) do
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

  def verify_attempt_directory(attempt_path, stat_fun) do
    case stat_fun.(attempt_path) do
      {:error, :enoent} -> :ok
      {:ok, %File.Stat{type: :directory}} -> verify_private_directory(attempt_path, stat_fun)
      _invalid_stat -> {:error, :unsafe_directory}
    end
  end

  # The private attempt directory protects the candidate, so removal needs an
  # owned regular file rather than a private mode of its own.
  def remove_known_file(path, stat_fun) do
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

  def remove_attempt_directory(attempt_path, book_path) do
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

  def sync_directory(path) do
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
end
