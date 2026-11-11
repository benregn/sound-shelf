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

  @enforce_keys [:audiobook_id, :storage_directory, :source_directory, :absolute_directory]
  defstruct [:audiobook_id, :storage_directory, :source_directory, :absolute_directory]

  @typedoc """
  The allocation of a source attempt.

  `source_directory` is the generated relative directory beneath the reserved
  `storage_directory`; `absolute_directory` is its validated absolute path,
  the only value a trusted writer uses. The reserved identity and directory
  are repeated from the reservation for revalidation on every use.
  """
  @type t :: %__MODULE__{
          audiobook_id: String.t(),
          storage_directory: String.t(),
          source_directory: String.t(),
          absolute_directory: String.t()
        }
end
