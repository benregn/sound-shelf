defmodule SoundShelf.Library.Audiobook.Changes.AcceptHlsImport do
  @moduledoc """
  Accepts the reserved identity of an approved HLS import.

  A trusted caller reserves the identity of the import with
  `SoundShelf.Storage.reserve_audiobook/2` and passes the returned reference
  as the private `reservation` argument of the `accept_hls` action. The
  reference carries exactly two values: the reserved `audiobook_id` and the
  reserved `storage_directory`. The action copies them into the record's
  identity and its directory and it records the HLS acquisition kind, so no
  ordinary input can choose them.

  An HLS audiobook has no source yet. The recording is acquired later, by the
  worker, and its source reference is recorded then, so the record starts
  without a retained source.

  A rejected import leaves its reservation behind, so the action cleans it up
  after its transaction: the empty reservation is removed. Only a known
  rejection is cleaned up. An unknown outcome, such as a database error that
  cannot say whether the record was written, keeps the reservation and stays
  an uncertain acceptance. The cleanup never touches a committed identity: a
  record with the same identity keeps its reservation.

  `cleanup_rejected_reservation/2` is that same cleanup as a callable path. A
  rejection that Ash finds before the transaction, such as a missing
  reservation, never reaches the transaction hook, so the trusted caller runs
  this path for those errors.

  The acceptance also starts the import. The action's own `EnqueueImport`
  change inserts the import job inside the acceptance transaction, so the
  record and its job commit together or not at all. The job carries nothing
  but the audiobook ID.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias SoundShelf.Library.Audiobook.AcceptanceOutcome
  alias SoundShelf.Storage

  require Logger

  @reference_keys [:audiobook_id, :storage_directory]

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    case reservation(changeset) do
      {:ok, reservation} ->
        changeset
        |> Ash.Changeset.force_change_attribute(:id, reservation.audiobook_id)
        |> Ash.Changeset.force_change_attribute(:storage_directory, reservation.storage_directory)
        |> Ash.Changeset.force_change_attribute(:acquisition_kind, :hls)
        |> attach_cleanup(reservation)

      :missing ->
        changeset

      {:error, _reason} ->
        Ash.Changeset.add_error(changeset, invalid_reservation())
    end
  end

  @doc """
  Removes the empty reservation of a rejected import.

  The reservation is the one the trusted caller passed to the action. The
  cleanup is skipped when a record with the same identity exists, so a
  committed audiobook keeps its reservation.

  It returns `:ok` when the reservation is gone, `{:error, :committed}` when a
  committed audiobook owns it, `{:error, :uncertain}` when the outcome of the
  acceptance could not be read, and `{:error, reason}` when the cleanup was
  refused.
  """
  @spec cleanup_rejected_reservation(map(), keyword()) :: :ok | {:error, atom()}
  def cleanup_rejected_reservation(reservation, opts \\ []) do
    with {:ok, reservation} <- validate_reservation(reservation),
         :ok <- AcceptanceOutcome.ensure_uncommitted(reservation.audiobook_id) do
      remove_reservation(reservation, opts)
    end
  end

  # The reservation is private input, so it never arrives as ordinary input.
  defp reservation(changeset) do
    case Ash.Changeset.fetch_argument(changeset, :reservation) do
      {:ok, reservation} -> validate_reservation(reservation)
      :error -> :missing
    end
  end

  # The reference has to be exactly the two values of a reserved identity.
  defp validate_reservation(reservation) when is_map(reservation) do
    keys = reservation |> Map.keys() |> Enum.sort()

    with true <- keys == @reference_keys,
         %{audiobook_id: audiobook_id, storage_directory: directory} <- reservation,
         true <- is_binary(audiobook_id) and is_binary(directory),
         true <- uuid_v7?(audiobook_id),
         true <- reserved_directory?(directory) do
      {:ok, %{audiobook_id: audiobook_id, storage_directory: directory}}
    else
      _invalid -> {:error, :invalid_reference}
    end
  end

  defp validate_reservation(_reservation), do: {:error, :invalid_reference}

  # The reserved directory is an author and a book below the storage root.
  defp reserved_directory?(directory) do
    case String.split(directory, "/") do
      [author, book] ->
        author not in ["", ".", ".."] and book not in ["", ".", ".."] and
          byte_size(directory) <= 1024

      _other ->
        false
    end
  end

  defp uuid_v7?(identity),
    do: match?({:ok, _uuid}, Ecto.UUID.dump(identity)) and String.at(identity, 14) == "7"

  defp invalid_reservation do
    InvalidArgument.exception(
      field: :reservation,
      message: "must be a reserved identity"
    )
  end

  # The cleanup runs after the transaction, so a committed record is never
  # cleaned and a rolled back record leaves nothing behind.
  defp attach_cleanup(changeset, reservation) do
    root = Ash.Changeset.get_argument(changeset, :storage_root)

    AcceptanceOutcome.attach_cleanup(changeset, fn ->
      cleanup_rejected_reservation(reservation, root: root)
    end)
  end

  # The reservation holds nothing but its owner marker, so an owned and empty
  # reservation is removed. A reservation that holds anything else is kept.
  defp remove_reservation(reservation, opts) do
    case Storage.discard_reservation(reservation, storage_options(opts)) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "hls_acceptance_cleanup_refused event=hls_acceptance_cleanup_refused id=#{reservation.audiobook_id} reason=#{reason}"
        )

        {:error, reason}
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
