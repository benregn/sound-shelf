defmodule SoundShelf.Storage.Master do
  @moduledoc """
  The typed reference of a book's published master inside a reservation.

  Callers build it from the owned record and the expected master path, and
  `SoundShelf.Storage.resolve_master/2` accepts only it. It names values
  only: the storage operation resolves it against the owned marker on every
  use, so a reference is a claim, never proof.
  """

  # The definition schema derives the struct, its enforced keys and the `t/0`
  # type below. The reference is produced inside the storage boundary only,
  # so the schema is never parsed against external input.
  @schema Zoi.struct(__MODULE__, %{
            audiobook_id: Zoi.string(),
            storage_directory: Zoi.string(),
            master_path: Zoi.string()
          })

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @typedoc """
  The master reference of a reservation.

  `master_path` is the stored relative path inside the reserved directory,
  the sanitized title with a `.mp3` or `.m4a` extension. The reserved
  identity and directory are repeated for revalidation on every use.
  """
  @type t :: unquote(Zoi.type_spec(@schema))
end
