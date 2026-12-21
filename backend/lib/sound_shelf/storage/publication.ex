defmodule SoundShelf.Storage.Publication do
  @moduledoc """
  Internal candidate, publication and master-resolution machinery for the storage namespace.

  This module owns candidate-attempt allocation and cleanup, expected master
  paths, exclusive publication and master resolution. It is not part of the
  public storage facade.
  """

  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Master
  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Sources

  @attempt_prefix ".attempt-"
  @max_name_bytes 255
  # Allocation retry caps are compile-time guard constants. This candidate-attempt
  # bound is independent of Sources' source-attempt bound, even though both are five.
  @attempt_attempts 5
  @attempt_name ~r/^\.attempt-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

  def allocate_candidate_attempt(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, _name, extension} <- Sources.source_reference_parts(reference),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         basename = candidate_basename(extension),
         {:ok, name, attempt_path} <- open_attempt(book_path, basename, stat_fun) do
      {:ok,
       %CandidateAttempt{
         source: reference,
         attempt_directory: directory <> "/" <> name,
         candidate_path: Path.join(attempt_path, basename),
         candidate_reference: directory <> "/" <> name <> "/" <> basename
       }}
    end
  end

  def discard_candidate_attempt(attempt, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, _source_name, extension} <-
           candidate_source(attempt),
         {:ok, name} <- attempt_name(directory, attempt),
         :ok <- PrivateTree.validate_root(root, stat_fun),
         book_path = Path.join(root, directory),
         :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         attempt_path = Path.join(root, directory <> "/" <> name),
         :ok <- PrivateTree.verify_attempt_directory(attempt_path, stat_fun),
         :ok <-
           attempt_path
           |> Path.join(candidate_basename(extension))
           |> PrivateTree.remove_known_file(stat_fun) do
      PrivateTree.remove_attempt_directory(attempt_path, book_path)
    end
  end

  def expected_master_path(reference, title) do
    with {:ok, _identity, directory, _name, extension} <-
           Sources.source_reference_parts(reference),
         {:ok, master} <- master_basename(title, extension) do
      {:ok, directory <> "/" <> master}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  def publish_master(reference, title, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)
    sync_fun = Keyword.get(opts, :sync_directory_fun, &PrivateTree.sync_directory/1)

    with {:ok, root} <- PrivateTree.storage_root(opts),
         {:ok, identity, directory, extension} <- publication_parts(reference),
         {:ok, name} <- candidate_attempt_name(directory, extension, reference),
         :ok <- PrivateTree.validate_root(root, stat_fun) do
      link_master(
        root,
        identity,
        directory,
        extension,
        name,
        title,
        stat_fun,
        sync_fun
      )
    else
      {:error, reason} -> {:error, publication_reason(reason)}
    end
  end

  def resolve_master(reference, opts \\ []) do
    stat_fun = PrivateTree.stat_fun(opts)

    result =
      with {:ok, root} <- PrivateTree.storage_root(opts),
           {:ok, identity, directory} <- PrivateTree.reservation_parts(reference),
           {:ok, master} <- master_reference_parts(reference, directory),
           :ok <- PrivateTree.validate_root(root, stat_fun),
           book_path = Path.join(root, directory),
           :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun) do
        book_path |> Path.join(master) |> resolve_master_file(stat_fun)
      end

    case result do
      {:error, reason} -> {:error, master_reason(reason)}
      _resolved -> result
    end
  end

  # Candidate descriptors carry the validated reference under :source. A
  # descriptor that is not a `CandidateAttempt` carrying a `Source` is refused
  # before its fields are read.
  def candidate_source(%CandidateAttempt{source: source}),
    do: Sources.source_reference_parts(source)

  def candidate_source(_descriptor), do: {:error, :invalid_reference}

  def open_attempt(book_path, basename, stat_fun) do
    case create_attempt_directory(book_path, 0) do
      {:ok, name, attempt_path} ->
        ready_attempt(name, attempt_path, book_path, basename, stat_fun)

      error ->
        error
    end
  end

  def ready_attempt(name, attempt_path, book_path, basename, stat_fun) do
    with :ok <- PrivateTree.sync_directory(book_path),
         true <- absent_candidate?(attempt_path, basename, stat_fun) do
      {:ok, name, attempt_path}
    else
      _allocation_error ->
        _cleanup_result = File.rmdir(attempt_path)
        {:error, :candidate_allocation_failed}
    end
  end

  # The fixed candidate name always follows the validated source extension.
  def candidate_basename(extension), do: "candidate." <> extension

  def create_attempt_directory(_book_path, attempt) when attempt >= @attempt_attempts,
    do: {:error, :candidate_allocation_failed}

  def create_attempt_directory(book_path, attempt) do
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

  def absent_candidate?(attempt_path, basename, stat_fun) do
    candidate_path = Path.join(attempt_path, basename)

    match?({:error, :enoent}, stat_fun.(candidate_path))
  end

  def attempt_name(directory, attempt) do
    with %CandidateAttempt{attempt_directory: relative} <- attempt,
         true <- is_binary(relative),
         name when is_binary(name) <- String.replace_prefix(relative, directory <> "/", ""),
         true <- name != relative,
         true <- Regex.match?(@attempt_name, name) do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The publication needs the owned identity, the reserved directory and the
  # source codec, which decides the master extension.
  def publication_parts(reference) do
    case candidate_source(reference) do
      {:ok, identity, directory, _name, extension} -> {:ok, identity, directory, extension}
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # Only the generated candidate shape inside the reserved directory is
  # published. The absolute candidate path is never taken from the caller.
  # The descriptor's two relative values must agree: the attempt directory
  # is exactly the strict generated directory the candidate reference
  # implies, so one descriptor can never name one directory for a
  # replacement and another for a discard.
  def candidate_attempt_name(directory, extension, reference) do
    with %CandidateAttempt{
           candidate_reference: candidate_reference,
           attempt_directory: attempt_directory
         } <- reference,
         true <- is_binary(candidate_reference),
         true <- String.starts_with?(candidate_reference, directory <> "/"),
         [name, basename] <-
           candidate_reference
           |> String.replace_prefix(directory <> "/", "")
           |> String.split("/"),
         true <- Regex.match?(@attempt_name, name),
         true <- basename == candidate_basename(extension),
         true <- attempt_directory == directory <> "/" <> name do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  # The master name is the sanitized title and the source codec extension, so
  # the same title always names the same master.
  def master_basename(title, extension) do
    with {:ok, sanitized} <- PrivateTree.sanitize_component(title),
         name = sanitized <> "." <> extension,
         true <- byte_size(name) <= @max_name_bytes do
      {:ok, name}
    else
      _invalid_result -> {:error, :invalid_metadata_labels}
    end
  end

  def link_master(root, identity, directory, extension, name, title, stat_fun, sync_fun) do
    book_path = Path.join(root, directory)
    attempt_path = Path.join(root, directory <> "/" <> name)
    candidate = Path.join(attempt_path, candidate_basename(extension))

    with :ok <- PrivateTree.validate_owned_book(book_path, identity, directory, stat_fun),
         :ok <- PrivateTree.verify_private_directory(attempt_path, stat_fun),
         :ok <- PrivateTree.trusted_regular_file(candidate, stat_fun),
         :ok <- File.chmod(candidate, 0o600),
         :ok <- PrivateTree.regular_private_file(candidate, stat_fun),
         :ok <- PrivateTree.sync_file(candidate),
         {:ok, master} <- master_basename(title, extension),
         master_path = Path.join(book_path, master),
         :ok <- publish_link(candidate, master_path),
         :ok <- File.chmod(master_path, 0o600),
         :ok <- PrivateTree.sync_file(master_path),
         :ok <- PrivateTree.sync_directory_check(sync_fun, book_path) do
      {:ok, %{master_path: directory <> "/" <> master}}
    else
      {:error, reason} -> {:error, publication_reason(reason)}
      _unexpected_result -> {:error, :publication_failed}
    end
  end

  # The hard link is the only publication primitive: it creates the master
  # name atomically and refuses an existing destination.
  def publish_link(candidate, master_path) do
    case File.ln(candidate, master_path) do
      :ok ->
        :ok

      {:error, :eexist} ->
        {:error, :master_exists}

      {:error, reason} when reason in [:exdev, :eperm, :emlink] ->
        {:error, :publication_unsupported}

      {:error, _reason} ->
        {:error, :publication_failed}
    end
  end

  def publication_reason(reason)
      when reason in [
             :invalid_reference,
             :not_owned,
             :unsafe_directory,
             :unsafe_file,
             :unsafe_storage_root,
             :invalid_metadata_labels,
             :sync_failed,
             :master_exists,
             :publication_unsupported
           ],
      do: reason

  def publication_reason(_reason), do: :publication_failed

  # The stored master path is only used inside the reserved directory, and its
  # name has to look like a generated master name.
  def master_reference_parts(reference, directory) do
    with %Master{master_path: master_path} <- reference,
         true <- is_binary(master_path),
         true <- String.starts_with?(master_path, directory <> "/"),
         basename <- String.replace_prefix(master_path, directory <> "/", ""),
         true <- basename != master_path,
         true <- master_basename?(basename) do
      {:ok, basename}
    else
      _invalid_result -> {:error, :invalid_reference}
    end
  end

  def master_basename?(basename) do
    with true <- String.valid?(basename),
         true <- byte_size(basename) <= @max_name_bytes,
         extension when extension in [".mp3", ".m4a"] <- Path.extname(basename),
         stem = String.replace_suffix(basename, extension, ""),
         {:ok, sanitized} <- PrivateTree.sanitize_component(stem),
         true <- sanitized == stem do
      true
    else
      _invalid_result -> false
    end
  end

  def resolve_master_file(path, stat_fun) do
    case stat_fun.(path) do
      {:error, :enoent} ->
        {:error, :master_missing}

      {:ok, %File.Stat{type: :regular}} ->
        case PrivateTree.regular_private_file(path, stat_fun) do
          :ok -> {:ok, path}
          {:error, _reason} -> {:error, :unsafe_file}
        end

      _invalid_stat ->
        {:error, :unsafe_file}
    end
  end

  def master_reason(:not_owned), do: :not_owned
  def master_reason(:unsafe_storage_root), do: :unsafe_storage_root
  def master_reason(:master_missing), do: :master_missing
  def master_reason(:unsafe_file), do: :unsafe_file
  def master_reason(_reason), do: :invalid_reference
end
