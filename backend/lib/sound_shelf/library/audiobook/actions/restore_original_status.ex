defmodule SoundShelf.Library.Audiobook.Actions.RestoreOriginalStatus do
  @moduledoc """
  The availability of one audiobook's restorable original backup.

  This is the read-only availability signal behind the restore control. It
  answers only whether the owned ready book still has a strictly named,
  private `.pre-chapters` backup or live restore claim for its master. It does not probe the
  master's chapters and it does not predict that a later restore will still
  find the backup: the monthly sweep or a restore that already started can
  remove it between the read and the click. The mutating action checks
  everything again.

  No caller chooses a path or a backup name. The resolution revalidates the
  storage root, the owner marker, the master and the backup namespace, and a
  missing backup is distinguished from a master or backup tree that cannot
  safely be read.
  """

  use Ash.TypedStruct

  alias SoundShelf.Library.Audiobook.Actions.ReadyMaster
  alias SoundShelf.Storage

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:available, :no_backup, :not_found, :not_ready, :master_unavailable]]
  end

  @doc """
  Reads the backup availability of one audiobook.

  The audiobook ID is the only ordinary input. The storage root is trusted
  per-call input: production leaves it unset and uses the configured root.
  """
  @spec resolve(String.t(), String.t() | nil) :: {:ok, struct()}
  def resolve(audiobook_id, storage_root) when is_binary(audiobook_id) do
    {:ok, of(ReadyMaster.resolve(audiobook_id, storage_root), storage_root)}
  end

  defp of({:ok, reference, _master_path, _path}, storage_root) do
    case Storage.resolve_chapter_backup(reference, storage_options(storage_root)) do
      {:ok, _backup_path} -> %__MODULE__{outcome: :available}
      {:error, :backup_missing} -> %__MODULE__{outcome: :no_backup}
      {:error, _reason} -> %__MODULE__{outcome: :master_unavailable}
    end
  end

  defp of({:error, :not_found}, _storage_root), do: %__MODULE__{outcome: :not_found}

  defp of({:error, :not_ready}, _storage_root), do: %__MODULE__{outcome: :not_ready}

  defp of({:error, _reason}, _storage_root), do: %__MODULE__{outcome: :master_unavailable}

  defp storage_options(storage_root) when is_binary(storage_root), do: [root: storage_root]
  defp storage_options(_storage_root), do: []
end
