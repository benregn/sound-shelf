defmodule SoundShelf.Library.Audiobook.Actions.CoverRead do
  @moduledoc """
  The trusted resolution of one audiobook's owned supplied cover.

  The audiobook ID is the only ordinary input. No caller chooses a path, a
  filename, a root or a file: the record's own identity and its own recorded
  cover decide what is resolved.

  The resolution reloads the record and reads its own state:

  - An unknown audiobook, whether its ID is malformed or simply unknown, has
    no cover. The outcome is `:not_found`.
  - An audiobook without a recorded cover has nothing to serve. The outcome
    is `:no_cover`. This includes an audiobook whose artwork warning was
    recorded without a saved cover.
  - An audiobook with a recorded cover resolves it through the storage
    module's checked owned-cover resolution. A saved cover is independent
    of audio readiness: a processing, a ready and a failed audiobook all
    resolve the same owned cover. The marker, the directory, the private
    regular file and the fixed cover name are all checked again, so a
    foreign directory, a symlink and a cover that is not a private owned
    file are refused. The cover also has to be readable, nonempty and no
    larger than the byte bound the supplied-cover fetch applies, so a
    read never answers with an empty or unbounded body. The outcome is
    `:unavailable`.

  The resolved cover is read once, through the single handle the
  resolution opens, so the returned bytes are the bytes of the file that
  handle opened. The name is looked up again between the storage checks
  and that open: the storage root and the book directory are private to
  the application user, and only that user could swap the checked file
  in that gap — a swap is then served rather than refused. That is the
  same exposure the storage module already accepts between its own
  sequential checked reads, and this boundary does not claim to close it.

  The result is technical file information for trusted server code: the
  cover bytes and the media type of the backend's own allowlist, derived
  from the fixed cover name and never from a caller. It is not a public
  response, and an outcome that is not `:available` carries no file
  information at all.
  """

  use Ash.TypedStruct

  alias SoundShelf.Library
  alias SoundShelf.Media
  alias SoundShelf.Storage

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:available, :not_found, :no_cover, :unavailable]]

    # The bytes of the owned cover, read through the handle the resolution
    # opened. They are set only for an available cover and never leave
    # trusted server code.
    field :bytes, :binary

    # The media type of the backend's own allowlist.
    field :media_type, :string
  end

  @doc """
  Resolves the owned supplied cover of one audiobook.

  The audiobook ID is the only ordinary input. The storage root is trusted
  per-call input: production leaves it unset and uses the configured root.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, struct()}
  def resolve(audiobook_id, storage_root \\ nil) when is_binary(audiobook_id) do
    {:ok, of(fetch(audiobook_id), storage_root)}
  end

  # The record of the audiobook, reloaded from the database. An ID that
  # names no audiobook has no cover.
  defp fetch(audiobook_id) do
    case Library.get_audiobook(audiobook_id) do
      {:ok, record} -> record
      {:error, _error} -> nil
    end
  end

  defp of(nil, _storage_root), do: %__MODULE__{outcome: :not_found}

  defp of(%{cover_path: nil}, _storage_root), do: %__MODULE__{outcome: :no_cover}

  # The recorded cover of the record, in every lifecycle state.
  defp of(%{cover_path: cover_path} = record, storage_root) when is_binary(cover_path) do
    with {:ok, path} <- resolve_owned_cover(record, cover_path, storage_root),
         {:ok, media_type} <- media_type(path),
         {:ok, bytes} <- read_cover(path) do
      %__MODULE__{outcome: :available, bytes: bytes, media_type: media_type}
    else
      {:error, _reason} -> %__MODULE__{outcome: :unavailable}
    end
  end

  defp of(_record, _storage_root), do: %__MODULE__{outcome: :unavailable}

  # The checked owned-cover resolution of the storage module. The reference
  # carries the record's own identity and its own recorded cover.
  defp resolve_owned_cover(record, cover_path, storage_root) do
    reference = %Storage.Cover{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      cover_path: cover_path
    }

    Storage.resolve_cover(reference, storage_options(storage_root))
  end

  # The storage root comes from the trusted per-call input. Without it the
  # storage module uses the configured root.
  defp storage_options(storage_root) when is_binary(storage_root), do: [root: storage_root]
  defp storage_options(_storage_root), do: []

  # The media type comes from the backend's own allowlist, so a cover that
  # is not the fixed JPEG or PNG name is never served. The storage module
  # already accepts exactly those two names; this keeps the allowlist in
  # one place for the response.
  defp media_type(path) do
    case Path.basename(path) do
      "cover.jpg" -> {:ok, "image/jpeg"}
      "cover.png" -> {:ok, "image/png"}
      _other_name -> {:error, :invalid_cover}
    end
  end

  # The cover has to be readable, nonempty and bounded. Its bytes are
  # read through the single handle the resolution opens, capped at one
  # byte more than the supplied-cover byte bound: the extra byte fails an
  # oversized file instead of truncating it silently. Nothing is decoded.
  defp read_cover(path) do
    case File.open(path, [:read, :binary, :non_blocking]) do
      {:ok, file} ->
        bytes = bounded_bytes(file)
        _closed = File.close(file)
        bytes

      {:error, _reason} ->
        {:error, :cover_unavailable}
    end
  end

  # The read asks for one byte more than the bound the supplied-cover
  # fetch applies, so the answer can never be a truncated cover and a
  # file can never grow past the limit between check and read.
  defp bounded_bytes(file) do
    limit = Media.Cover.max_bytes()

    with data when is_binary(data) <- IO.binread(file, limit + 1),
         true <- data != "",
         true <- byte_size(data) <= limit do
      {:ok, data}
    else
      _unavailable -> {:error, :cover_unavailable}
    end
  end
end
