defmodule SoundShelf.Storage.CandidateAttempt do
  @moduledoc """
  The wider descriptor of one candidate attempt on a finished source.

  `SoundShelf.Storage.allocate_candidate_attempt/2` returns it fully
  populated; cleanup and publication callers reconstruct the fields they
  know. It always carries the validated `SoundShelf.Storage.Source` under
  `:source` — never an inlined copy of its fields.
  """

  @enforce_keys [:source, :attempt_directory, :candidate_reference]
  defstruct [:source, :attempt_directory, :candidate_path, :candidate_reference]

  @typedoc """
  The descriptor of a candidate attempt.

  `attempt_directory` and `candidate_reference` are the generated relative
  values inside the reserved directory. `candidate_path` is the absolute
  candidate path and is only populated by
  `SoundShelf.Storage.allocate_candidate_attempt/2`, the only producer a
  trusted encoder uses.
  """
  @type t :: %__MODULE__{
          source: SoundShelf.Storage.Source.t(),
          attempt_directory: String.t(),
          candidate_path: String.t() | nil,
          candidate_reference: String.t()
        }
end
