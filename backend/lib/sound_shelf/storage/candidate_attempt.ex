defmodule SoundShelf.Storage.CandidateAttempt do
  @moduledoc """
  The wider descriptor of one candidate attempt on a finished source.

  `SoundShelf.Storage.allocate_candidate_attempt/2` returns it fully
  populated; cleanup and publication callers reconstruct the fields they
  know. It always carries the validated `SoundShelf.Storage.Source` under
  `:source` — never an inlined copy of its fields.
  """

  # The definition schema derives the struct, its enforced keys and the `t/0`
  # type below. `candidate_path` is optional: it is only populated by
  # `SoundShelf.Storage.allocate_candidate_attempt/2`, the single producer a
  # trusted encoder uses, so it is not an enforced key. The attempt is
  # produced inside the storage boundary only, so the schema is never parsed
  # against external input.
  # `source` keeps the nested `Source.t()` field types in the derived `t/0`
  # spec: the field-less struct schema would otherwise degrade to the bare
  # `%Source{}` shape. The `typespec` option only names the generated type;
  # it does not validate.
  @schema Zoi.struct(__MODULE__, %{
            source:
              Zoi.struct(SoundShelf.Storage.Source,
                typespec: quote(do: SoundShelf.Storage.Source.t())
              ),
            attempt_directory: Zoi.string(),
            candidate_path: Zoi.string() |> Zoi.optional(),
            candidate_reference: Zoi.string()
          })

  @enforce_keys Zoi.Struct.enforce_keys(@schema)
  defstruct Zoi.Struct.struct_fields(@schema)

  @typedoc """
  The descriptor of a candidate attempt.

  `attempt_directory` and `candidate_reference` are the generated relative
  values inside the reserved directory. `candidate_path` is the absolute
  candidate path and is only populated by
  `SoundShelf.Storage.allocate_candidate_attempt/2`, the only producer a
  trusted encoder uses.
  """
  @type t :: unquote(Zoi.type_spec(@schema))
end
