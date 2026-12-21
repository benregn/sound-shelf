defmodule SoundShelf.Media.Attempt do
  @moduledoc """
  Internal preparation context carrying an owned storage candidate and verification expectations.

  This context stays within `SoundShelf.Media`; callers receive a verified candidate instead.
  """

  alias SoundShelf.Storage.CandidateAttempt

  @type t :: %__MODULE__{
          attempt: CandidateAttempt.t(),
          expected_tags: [{String.t(), String.t()}],
          expected_chapters: [map()],
          expected_artwork: map(),
          codec: String.t(),
          demuxer: String.t(),
          sample_rate: pos_integer(),
          channels: pos_integer(),
          source_duration: float(),
          source_loudness: float(),
          normalization_type: atom() | nil
        }

  defstruct attempt: nil,
            expected_tags: [],
            expected_chapters: [],
            expected_artwork: nil,
            codec: nil,
            demuxer: nil,
            sample_rate: nil,
            channels: nil,
            source_duration: nil,
            source_loudness: nil,
            normalization_type: nil
end
