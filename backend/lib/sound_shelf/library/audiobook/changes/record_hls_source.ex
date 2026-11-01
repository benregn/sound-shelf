defmodule SoundShelf.Library.Audiobook.Changes.RecordHlsSource do
  @moduledoc """
  Records the acquired source of an HLS audiobook.

  The trusted worker acquires the recording with `SoundShelf.HLS.acquire/3`
  and passes the returned neutral reference as the private `source_reference`
  argument of the `record_hls_source` action. The reference carries exactly
  three values: the `audiobook_id`, the `storage_directory` and the relative
  `source_path` of the acquired source.

  The reference has to name this audiobook: its identity has to be the
  identity of the record, its directory has to be the directory of the record
  and its source has to live inside that directory. The action stores the
  source path of this audiobook and nothing else, so no caller can point a
  record at a foreign or absolute path.

  The identity and the directory of a record never change, so the reference
  is checked against facts that cannot go stale. The state of the record is
  checked by the action's own persisted-state guard.

  The action never touches the filesystem. The storage module resolves the
  stored reference against the owned marker when the worker needs the file.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument

  @reference_keys [:audiobook_id, :source_path, :storage_directory]

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    case source_path(changeset) do
      {:ok, source_path} ->
        Ash.Changeset.force_change_attribute(changeset, :upload_path, source_path)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  @impl Ash.Resource.Change
  def atomic(changeset, _opts, _context) do
    with {:ok, source_path} <- source_path(changeset) do
      {:atomic, %{upload_path: source_path}}
    end
  end

  # The reference has to be exactly the three values of an acquired source,
  # and it has to name this audiobook.
  defp source_path(changeset) do
    with {:ok, reference} <- fetch_reference(changeset),
         {:ok, record} <- record(changeset),
         :ok <- validate_reference(reference, record) do
      {:ok, reference.source_path}
    end
  end

  defp fetch_reference(changeset) do
    case Ash.Changeset.fetch_argument(changeset, :source_reference) do
      {:ok, reference} -> validate_shape(reference)
      :error -> {:error, invalid_reference()}
    end
  end

  defp validate_shape(reference) when is_map(reference) do
    keys = reference |> Map.keys() |> Enum.sort()

    with true <- keys == @reference_keys,
         %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path} <-
           reference,
         true <- is_binary(audiobook_id) and is_binary(directory) and is_binary(source_path) do
      {:ok, %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path}}
    else
      _invalid -> {:error, invalid_reference()}
    end
  end

  defp validate_shape(_reference), do: {:error, invalid_reference()}

  # The record is the one the action updates. Its identity and its directory
  # never change, so the reference is checked against facts that cannot go
  # stale.
  defp record(%{data: %{id: id, storage_directory: directory, acquisition_kind: kind}})
       when is_binary(id) and is_binary(directory) do
    {:ok, %{id: id, storage_directory: directory, acquisition_kind: kind}}
  end

  defp record(_changeset), do: {:error, invalid_reference()}

  defp validate_reference(reference, record) do
    cond do
      record.acquisition_kind != :hls ->
        {:error, invalid_reference()}

      reference.audiobook_id != record.id ->
        {:error, invalid_reference()}

      reference.storage_directory != record.storage_directory ->
        {:error, invalid_reference()}

      not String.starts_with?(reference.source_path, record.storage_directory <> "/") ->
        {:error, invalid_reference()}

      true ->
        :ok
    end
  end

  defp invalid_reference do
    InvalidArgument.exception(
      field: :source_reference,
      message: "must be the acquired source of this audiobook"
    )
  end
end
