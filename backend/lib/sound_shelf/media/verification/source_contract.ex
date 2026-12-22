defmodule SoundShelf.Media.Verification.SourceContract do
  @moduledoc """
  The expectations a normalized candidate or published master must satisfy.

  The contract is built once from the owned source and the approved
  metadata: the approved codec, container, sample rate and channel layout,
  the freshly measured decoded source duration and its encode tolerances,
  the loudness measurement the encode consumes, the exact expected tags,
  the supported source chapters and the artwork expectation. It is the
  single place where the verification baseline means the source.
  """

  alias SoundShelf.Audio
  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.ChapterShape
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata

  @type t :: %__MODULE__{
          codec: String.t(),
          demuxer: String.t(),
          sample_rate: pos_integer(),
          channels: pos_integer(),
          source_duration: float(),
          measurement: map(),
          expected_tags: [{String.t(), String.t()}],
          expected_chapters: [map()],
          chapter_tolerance: float(),
          expected_artwork: map()
        }

  defstruct codec: nil,
            demuxer: nil,
            sample_rate: nil,
            channels: nil,
            source_duration: nil,
            measurement: nil,
            expected_tags: [],
            expected_chapters: [],
            chapter_tolerance: nil,
            expected_artwork: nil

  # Builds the contract of one owned source reference. The metadata is the
  # already validated approved metadata of the book. The resolution, the
  # probe, the approved format, the artwork expectation and the measurement
  # are the orchestration the preparation and the published-master
  # verification share; the resolved source is returned with the contract
  # because the preparation encodes from it.
  @spec build(SoundShelf.Storage.Source.t(), map(), keyword()) ::
          {:ok, t(), String.t()} | {:error, atom()}
  def build(reference, metadata, opts) do
    with {:ok, source} <- FFmpeg.resolve(reference, opts),
         {:ok, media} <- Audio.probe(source, FFmpeg.probe_options(opts)),
         {:ok, format} <- FFmpeg.supported_format(media),
         {:ok, artwork} <- Artwork.expected_artwork(source, media, opts),
         {:ok, measurement} <- FFmpeg.measure(source, format, opts) do
      {:ok,
       %__MODULE__{
         codec: format.codec,
         demuxer: format.demuxer,
         sample_rate: format.sample_rate,
         channels: format.channels,
         source_duration: measurement.duration,
         measurement: measurement.values,
         expected_tags: Metadata.expected_tags(media.tags, metadata),
         expected_chapters: ChapterShape.supported_chapters(media.chapters),
         chapter_tolerance: ChapterShape.chapter_tolerance(format),
         expected_artwork: artwork
       }, source}
    end
  end
end
