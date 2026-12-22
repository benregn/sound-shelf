defmodule SoundShelf.Media.Attempt do
  @moduledoc """
  Internal preparation context carrying an owned storage candidate attempt
  and the encode observations the verification does not own.

  The verification expectations are the source contract, carried once by the
  preparation itself. This context stays within `SoundShelf.Media`; callers
  receive a verified candidate instead.
  """

  alias SoundShelf.Storage.CandidateAttempt

  @type t :: %__MODULE__{
          attempt: CandidateAttempt.t(),
          source_loudness: float(),
          normalization_type: atom() | nil
        }

  defstruct attempt: nil,
            source_loudness: nil,
            normalization_type: nil
end
