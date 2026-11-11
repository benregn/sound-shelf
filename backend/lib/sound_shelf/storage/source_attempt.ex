defmodule SoundShelf.Storage.SourceAttempt do
  @moduledoc """
  The unfinished allocation of one source attempt inside a reservation.

  `SoundShelf.Storage.allocate_source_attempt/2` returns it, the trusted
  writer produces `source.<ext>` inside its private `absolute_directory`, and
  `SoundShelf.Storage.finish_source_attempt/3` validates the finished file
  into a `SoundShelf.Storage.Source`. A discarded attempt is removed through
  `SoundShelf.Storage.discard_source_attempt/3` before any finished source
  exists.
  """

  # The definition schema derives the struct, its enforced keys and the `t/0`
  # type below. The attempt is produced inside the storage boundary only, so
  # the schema is never parsed against external input.
  @schema Zoi.struct(__MODULE__, %{
            audiobook_id: Zoi.string(),
            storage_directory: Zoi.string(),
            source_directory: Zoi.string(),
            absolute_directory: Zoi.string()
          })

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @typedoc """
  The allocation of a source attempt.

  `source_directory` is the generated relative directory beneath the reserved
  `storage_directory`; `absolute_directory` is its validated absolute path,
  the only value a trusted writer uses. The reserved identity and directory
  are repeated from the reservation for revalidation on every use.
  """
  @type t :: unquote(Zoi.type_spec(@schema))
end
