defmodule SoundShelfWeb.StorageRoot do
  @moduledoc """
  The trusted storage root of a request, as private arguments.

  The key lives in `conn.private`, which no client can write, so it is a
  server-private seam and not a public override. Production never sets it,
  so the configured root is used.
  """

  @storage_root_key :sound_shelf_storage_root

  @doc """
  The trusted arguments of this call for the storage-backed domain actions.
  """
  @spec private_arguments(Plug.Conn.t()) :: %{optional(:storage_root) => String.t()}
  def private_arguments(conn) do
    case conn.private[@storage_root_key] do
      root when is_binary(root) -> %{storage_root: root}
      _other -> %{}
    end
  end
end
