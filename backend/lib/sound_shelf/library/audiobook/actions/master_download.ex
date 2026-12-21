defmodule SoundShelf.Library.Audiobook.Actions.MasterDownload do
  @moduledoc """
  The trusted resolution of one audiobook's owned ready master.

  The audiobook ID is the only ordinary input. No caller chooses a path, a
  filename, a root or a file: the record's own identity and its own published
  master decide what is resolved.

  The resolution reloads the record and reads its own state:

  - An unknown audiobook, whether its ID is malformed or simply unknown, has
    no master. The outcome is `:not_found`.
  - An audiobook that is still processing or that has failed has no usable
    master yet. The outcome is `:not_ready`.
  - A ready audiobook resolves its owned master through the storage module's
    checked owned-master resolution. The marker, the directory, the private
    regular file and the name of the master are all checked again, so a
    foreign directory, a symlink and a master that is not a private owned
    file are refused. The master also has to be readable and it must not be
    an empty file, so a download never answers with an empty body. The
    outcome is `:unavailable`, with a bounded reason.

  The resolution reads and writes nothing. It never decodes the master, never
  encodes anything and never touches the retained source: a ready audiobook
  stays downloadable when its source is already gone and when its cleanup
  left something behind.

  The result is technical file information for trusted server code: the
  absolute path of the owned master, a safe bounded attachment filename and
  the media type of the backend's own allowlist. It is not a public response,
  and an outcome that is not `:available` carries no file information at all.
  """

  use Ash.TypedStruct

  alias SoundShelf.Audio
  alias SoundShelf.Library.Audiobook.Actions.ReadyMaster

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:available, :not_found, :not_ready, :unavailable]]

    # The absolute path of the owned master. It is set only for an available
    # master and never leaves trusted server code.
    field :path, :string

    # The typed owned-master reference the resolution built and storage
    # validated. It is set only for an available master and never leaves
    # trusted server code; consumers that only serve the file ignore it.
    field :reference, :struct, constraints: [instance_of: SoundShelf.Storage.Master]

    # The safe attachment filename of the master.
    field :filename, :string

    # The media type of the backend's own allowlist.
    field :media_type, :string

    # The bounded reason of an unavailable master.
    field :reason, :atom,
      constraints: [
        one_of: [
          :master_missing,
          :master_unreadable,
          :not_owned,
          :invalid_master,
          :unsafe_storage_root
        ]
      ]
  end

  @doc """
  Resolves the owned ready master of one audiobook.

  The audiobook ID is the only ordinary input. The storage root is trusted
  per-call input: production leaves it unset and uses the configured root.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, struct()}
  def resolve(audiobook_id, storage_root \\ nil) when is_binary(audiobook_id) do
    {:ok, of(ReadyMaster.resolve(audiobook_id, storage_root))}
  end

  # Only a ready audiobook owns a master that can be served. The shared
  # resolution has already revalidated the owned file; this action adds the
  # download's own filename, media-type and readability contract.
  defp of({:ok, reference, master_path, path}) do
    with {:ok, filename} <- safe_filename(master_path),
         {:ok, media_type} <- media_type(master_path),
         :ok <- readable(path) do
      %__MODULE__{
        outcome: :available,
        path: path,
        reference: reference,
        filename: filename,
        media_type: media_type
      }
    else
      {:error, reason} -> %__MODULE__{outcome: :unavailable, reason: reason}
    end
  end

  defp of({:error, :not_found}), do: %__MODULE__{outcome: :not_found}

  defp of({:error, :not_ready}), do: %__MODULE__{outcome: :not_ready}

  defp of({:error, reason}),
    do: %__MODULE__{outcome: :unavailable, reason: storage_reason(reason)}

  # The bounded reasons of the storage module. A raw reason never leaves this
  # module.
  defp storage_reason(:master_missing), do: :master_missing
  defp storage_reason(:unsafe_file), do: :master_unreadable
  defp storage_reason(:not_owned), do: :not_owned
  defp storage_reason(:unsafe_storage_root), do: :unsafe_storage_root
  defp storage_reason(_reason), do: :invalid_master

  # The attachment filename of the master. It is the master's own name, which
  # the storage module derived from the book's title.
  defp safe_filename(master_path) do
    filename = Path.basename(master_path)

    if safe_filename?(filename) do
      {:ok, filename}
    else
      {:error, :invalid_master}
    end
  end

  defp safe_filename?(filename) do
    String.valid?(filename) and byte_size(filename) <= 255 and
      filename not in [".", ".."] and
      not String.contains?(filename, "/") and
      not String.match?(filename, ~r/[\x00-\x1F\x7F]/)
  end

  # The media type comes from the backend's own allowlist, so a master of an
  # unsupported format is never served.
  defp media_type(master_path) do
    case Audio.format_for_path(master_path) do
      {:ok, format} -> {:ok, format.media_type}
      {:error, _reason} -> {:error, :invalid_master}
    end
  end

  # The master has to be readable and it has to hold something. The storage
  # module checked that it is a private owned regular file; this checks that
  # it can be served at all and that it is not an empty file, which would
  # answer a download with an empty body. The size is read from the opened
  # file itself, so no second path is looked up. Nothing is read and nothing
  # is decoded.
  defp readable(path) do
    case File.open(path, [:read, :binary, :non_blocking]) do
      {:ok, file} ->
        size = size(file)
        _closed = File.close(file)

        case size do
          {:ok, size} when size > 0 -> :ok
          {:ok, _size} -> {:error, :invalid_master}
          {:error, _reason} -> {:error, :invalid_master}
        end

      {:error, _reason} ->
        {:error, :master_unreadable}
    end
  end

  # The size of the opened master, read from the open handle itself.
  defp size(file) do
    case :file.position(file, :eof) do
      {:ok, size} when is_integer(size) -> {:ok, size}
      _unknown_size -> {:error, :unknown_size}
    end
  end
end
