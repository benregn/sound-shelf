defmodule SoundShelf.Library.Audiobook.Actions.ReadyMaster do
  @moduledoc """
  The shared trusted resolution of an action's ready master.

  Generic audiobook actions need the same meaning before they operate on a
  master: the record is reloaded, an absent record is not found, only a
  ready record has a usable master, the master reference is built from the
  record's own identity and stored master path, and storage revalidates that
  claim against the owned marker and file on every use.

  The internal resolution carries both the typed reference and the resolved
  absolute path. Neither is proof beyond this resolution: storage has just
  checked the owner marker, directory, private regular file and master name.
  The public action's outcome carries only the typed reference, never the
  path.
  """

  use Ash.TypedStruct

  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Storage

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:available, :not_found, :not_ready, :master_unavailable]]

    # The typed owned-master reference the resolution built and storage
    # validated. It is set only for an available master and never leaves
    # trusted server code.
    field :reference, :struct, constraints: [instance_of: SoundShelf.Storage.Master]

    # The bounded resolution reason of an unavailable master.
    field :reason, :atom,
      constraints: [
        one_of: [
          :invalid_master,
          :invalid_reference,
          :not_owned,
          :unsafe_storage_root,
          :master_missing,
          :unsafe_file
        ]
      ]
  end

  @doc """
  Resolves the owned master of one audiobook ID.

  The audiobook ID is ordinary input; the storage root is trusted per-call
  input. Without it the storage module uses the configured root.
  """
  @spec resolve(String.t(), String.t() | nil) ::
          {:ok, Storage.Master.t(), String.t(), String.t()} | {:error, atom()}
  def resolve(audiobook_id, storage_root) when is_binary(audiobook_id) do
    audiobook_id
    |> fetch()
    |> resolve_record(storage_root)
  end

  @doc """
  Resolves the owned master as the bounded outcome of the public action.

  Only an available outcome carries the typed reference. Every other
  resolution failure is the action's one master unavailability, with the
  resolution's own bounded atom kept as its reason for trusted server code.
  """
  @spec outcome(String.t(), String.t() | nil) :: {:ok, struct()}
  def outcome(audiobook_id, storage_root) when is_binary(audiobook_id) do
    {:ok, of_resolution(resolve(audiobook_id, storage_root))}
  end

  defp of_resolution({:ok, reference, _master_path, _path}) do
    struct!(__MODULE__, outcome: :available, reference: reference)
  end

  defp of_resolution({:error, reason}) when reason in [:not_found, :not_ready] do
    struct!(__MODULE__, outcome: reason)
  end

  defp of_resolution({:error, reason}) do
    struct!(__MODULE__, outcome: :master_unavailable, reason: reason)
  end

  defp fetch(audiobook_id) do
    case Ash.get(Audiobook, audiobook_id) do
      {:ok, record} -> record
      {:error, _error} -> nil
    end
  end

  defp resolve_record(nil, _storage_root), do: {:error, :not_found}

  defp resolve_record(%{state: :ready} = record, storage_root) do
    with {:ok, master_path} <- master_path(record),
         {:ok, reference} <- reference(record, master_path),
         {:ok, path} <- resolve_owned(reference, storage_root) do
      {:ok, reference, master_path, path}
    end
  end

  defp resolve_record(_record, _storage_root), do: {:error, :not_ready}

  # The published master of the record. A ready record always names one;
  # a record that does not is not a usable ready master.
  defp master_path(%{master_path: master_path}) when is_binary(master_path),
    do: {:ok, master_path}

  defp master_path(_record), do: {:error, :invalid_master}

  # The reference carries only values already owned by the record: its
  # identity, its reservation directory and its stored master path.
  defp reference(record, master_path) do
    {:ok,
     %Storage.Master{
       audiobook_id: record.id,
       storage_directory: record.storage_directory,
       master_path: master_path
     }}
  end

  defp resolve_owned(reference, storage_root) do
    Storage.resolve_master(reference, storage_options(storage_root))
  end

  defp storage_options(storage_root) when is_binary(storage_root), do: [root: storage_root]
  defp storage_options(_storage_root), do: []
end
