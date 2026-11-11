defmodule SoundShelf.Storage.Source do
  @moduledoc """
  The typed reference of a finished source inside a reservation.

  `SoundShelf.Storage.finish_source_attempt/3` returns the reference,
  `SoundShelf.Storage.stage_upload/3` and `SoundShelf.HLS.acquire/3` return
  it through, and the acceptance actions take it as their private source
  argument. It names values only: the storage operations resolve it against
  the owned marker on every use, so a reference is a claim, never proof.
  """

  # The definition schema derives the struct, its enforced keys and the `t/0`
  # type below. `source_path` is nullable because an internal reference can
  # name a record that has not retained a source yet, or released it after
  # cleanup; the boundary schema below stays strict about it.
  @schema Zoi.struct(__MODULE__, %{
            audiobook_id: Zoi.string(),
            storage_directory: Zoi.string(),
            source_path: Zoi.string() |> Zoi.nullable()
          })

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @typedoc """
  The source reference of a reservation.

  Every field names a relative value inside the reserved directory. A
  `source_path` of `nil` is an internal no-source claim: the record has not
  retained a source yet, or released it after cleanup. Internal callers can
  still read its identity and directory, but it resolves no source file —
  `SoundShelf.Storage.resolve_source/2` refuses it — and it never passes
  `cast/1`, which requires all three values to be strings.
  """
  @type t :: unquote(Zoi.type_spec(@schema))

  # The boundary schema: the struct itself, with exactly its declared fields
  # and every value a string — stricter than the definition schema, which
  # permits an internal nil source. `unrecognized_keys: :error` is
  # load-bearing — Zoi's default `:strip` would silently drop extra keys, so
  # a tagged term carrying more than the declared fields must fail here
  # instead.
  @cast_schema Zoi.struct(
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

  A `SoundShelf.Storage.Source` term with all three values as strings is
  accepted — including a map that spells the `__struct__` tag and exactly the
  declared fields, which is the same Elixir term as the struct. A plain map
  without the tag, a tagged term with extra or missing fields, a non-string
  value, another struct and any non-map input are all refused. Identity,
  directory and path rules beyond the type stay with the caller.
  """
  @spec cast(term()) :: {:ok, t()} | :error
  def cast(reference) do
    case Zoi.parse(@cast_schema, reference) do
      {:ok, reference} -> {:ok, reference}
      {:error, _errors} -> :error
    end
  end
end
