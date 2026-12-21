defmodule SoundShelf.Storage.Sources do
  @moduledoc """
  Internal source-reference and source-allocation machinery for the storage namespace.
  """

  alias SoundShelf.Storage.PrivateTree
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

  @source_prefix ".source-"
  @source_name ~r/^\.source-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/
  @attempt_attempts 5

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
