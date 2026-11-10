defmodule SoundShelf.Storage.Source do
  @moduledoc """
  The typed reference of a finished source inside a reservation.

  `SoundShelf.Storage.finish_source_attempt/3` returns the reference,
  `SoundShelf.Storage.stage_upload/3` and `SoundShelf.HLS.acquire/3` return
  it through, and the acceptance actions take it as their private source
  argument. It names values only: the storage operations resolve it against
  the owned marker on every use, so a reference is a claim, never proof.
  """

  @enforce_keys [:audiobook_id, :storage_directory, :source_path]
  defstruct [:audiobook_id, :storage_directory, :source_path]

  @typedoc """
  The source reference of a reservation.

  Every field names a relative value inside the reserved directory. The
  `source_path` may be `nil` for a record that has no retained source yet:
  such a reference still resolves against the reservation but never passes
  `cast/1`, which requires all three values to be strings.
  """
  @type t :: %__MODULE__{
          audiobook_id: String.t(),
          storage_directory: String.t(),
          source_path: String.t() | nil
        }

  # The boundary schema: the struct itself, with exactly its declared fields
  # and every value a string. `unrecognized_keys: :error` refuses a map that
  # only claims the `__struct__` tag while carrying extra keys.
  @schema Zoi.struct(
            __MODULE__,
            %{
              audiobook_id: Zoi.string(),
              storage_directory: Zoi.string(),
              source_path: Zoi.string()
            },
            unrecognized_keys: :error
          )

  @doc """
  Validates a source reference at a private boundary.

  Only the `SoundShelf.Storage.Source` struct is accepted, and only when all
  three values are strings. A plain map of the same fields, a map that merely
  claims the `__struct__` tag, a struct with a missing or non-string value,
  another struct and any non-map input are all refused. Identity, directory
  and path rules beyond the type stay with the caller.
  """
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(reference) do
    case Zoi.parse(@schema, reference) do
      {:ok, reference} -> {:ok, reference}
      {:error, _errors} -> :error
    end
  end
end
