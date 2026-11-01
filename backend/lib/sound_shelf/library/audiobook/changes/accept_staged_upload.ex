defmodule SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload do
  @moduledoc """
  Accepts the identity of a staged upload reservation.

  A trusted caller stages an upload with `SoundShelf.Storage.stage_upload/3`
  and passes the returned reference as the private `staged_source` argument of
  the `accept_upload` action. The reference carries exactly three values: the
  reserved `audiobook_id`, the reserved `storage_directory` and the relative
  `source_path` of the staged source. The action copies them into the
  record's identity, its directory and its retained source reference, so no
  ordinary input can choose them.

  A rejected upload leaves its staged files behind, so the action cleans them
  up after its transaction: the known source is deleted first and the empty
  reservation afterwards. Only a known rejection is cleaned up. An unknown
  outcome, such as a database error that cannot say whether the record was
  written, keeps the staged source and stays an uncertain acceptance. The
  cleanup never touches a committed identity: a record with the same identity
  keeps its source, and a lookup that cannot read the outcome keeps the files
  too.

  `cleanup_rejected_source/2` is that same cleanup as a callable path. A
  rejection that Ash finds before the transaction, such as a missing or
  malformed staged reference, never reaches the transaction hook, so the
  trusted caller runs this path for those errors.

  The acceptance also starts the import. The action's own `EnqueueImport`
  change inserts the import job inside the acceptance transaction, so the
  record and its job commit together or not at all. The job carries nothing
  but the audiobook ID; its worker, its queue and its three attempts are the
  worker's own defaults. An active job for the same identity is a conflict:
  the record is rolled back, so an audiobook never owns two active import
  jobs. A refused insert rolls the record back as well.

  A rolled-back acceptance is a known rejection. The cleanup after the
  transaction removes the staged source as well, because nothing was
  committed.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Library.Audiobook.AcceptanceOutcome
  alias SoundShelf.Storage

  require Logger

  @reference_keys [:audiobook_id, :source_path, :storage_directory]

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    case staged_reference(changeset) do
      {:ok, reference} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:id, reference.audiobook_id)
        |> Ash.Changeset.force_change_attribute(:storage_directory, reference.storage_directory)
        |> Ash.Changeset.force_change_attribute(:upload_path, reference.source_path)
        |> attach_cleanup(reference)

      :missing ->
        changeset

      {:error, reason} ->
        Ash.Changeset.add_error(changeset, invalid_reference(reason))
    end
  end

  @doc """
  Removes the staged source of a rejected upload.

  The reference is the one the trusted caller passed to the action. The
  cleanup is skipped when a record with the same identity exists, so a
  committed audiobook keeps its source.

  It returns `:ok` when the staged files are gone, `{:error, :committed}`
  when a committed audiobook owns the source, `{:error, :uncertain}` when the
  outcome of the acceptance could not be read, and `{:error, reason}` when
  the cleanup was refused.
  """
  @spec cleanup_rejected_source(map(), keyword()) :: :ok | {:error, atom()}
  def cleanup_rejected_source(reference, opts \\ []) do
    with {:ok, reference} <- validate_reference(reference),
         :ok <- AcceptanceOutcome.ensure_uncommitted(reference.audiobook_id) do
      remove_staged_source(reference, opts)
    end
  end

  # The reference is private input, so it never arrives as ordinary input.
  defp staged_reference(changeset) do
    case Ash.Changeset.fetch_argument(changeset, :staged_source) do
      {:ok, reference} -> validate_reference(reference)
      :error -> :missing
    end
  end

  # The reference has to be exactly the three values of a staged source, and
  # the source has to live inside the reserved directory.
  defp validate_reference(reference) when is_map(reference) do
    keys = reference |> Map.keys() |> Enum.sort()

    with true <- keys == @reference_keys,
         %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path} <-
           reference,
         true <- is_binary(audiobook_id) and is_binary(directory) and is_binary(source_path),
         true <- uuid_v7?(audiobook_id) do
      if String.starts_with?(source_path, directory <> "/") do
        {:ok, %{audiobook_id: audiobook_id, storage_directory: directory, source_path: source_path}}
      else
        {:error, :invalid_source_path}
      end
    else
      _invalid -> {:error, :invalid_reference}
    end
  end

  defp validate_reference(_reference), do: {:error, :invalid_reference}

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  defp invalid_reference(:invalid_source_path),
    do:
      InvalidArgument.exception(
        field: :staged_source,
        message: "must name a source inside the reserved directory"
      )

  defp invalid_reference(_reason),
    do:
      InvalidArgument.exception(
        field: :staged_source,
        message: "must be a staged source reference"
      )

  # The cleanup runs after the transaction, so a committed record is never
  # cleaned and a rolled back record leaves nothing behind.
  defp attach_cleanup(changeset, reference) do
    root = Ash.Changeset.get_argument(changeset, :storage_root)

    AcceptanceOutcome.attach_cleanup(changeset, fn ->
      cleanup_rejected_source(reference, root: root)
    end)
  end

  defp remove_staged_source(reference, opts) do
    storage_opts = storage_options(opts)

    with {:ok, format} <- source_format(reference),
         :ok <- Storage.discard_source_attempt(reference, format, storage_opts),
         :ok <- Storage.discard_reservation(reference, storage_opts) do
      :ok
    else
      {:error, reason} ->
        Logger.warning(
          "upload_acceptance_cleanup_refused event=upload_acceptance_cleanup_refused id=#{reference.audiobook_id} reason=#{reason}"
        )

        {:error, reason}
    end
  end

  defp source_format(%{source_path: source_path}) do
    case Path.extname(source_path) do
      ".mp3" -> {:ok, :mp3}
      ".m4a" -> {:ok, :m4a}
      _extension -> {:error, :invalid_format}
    end
  end

  # Production uses the configured storage root; a test may pass its own.
  defp storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end
end
