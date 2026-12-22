defmodule SoundShelf.Media.Verification.PreservationContract do
  @moduledoc """
  The expectations a stream-copy remux must satisfy against its input.

  The contract is built once from the probed input file plus the one
  intended change of the operation: the compressed audio byte-identical,
  the codec, container and layout unchanged, the supported tags and the
  artwork preserved except an explicit replacement, and the chapters
  exactly as written, absent as restored, or unchanged as copied. The
  input's compressed audio is hashed once at build, so the output is
  compared against it without measuring the input again.
  """

  alias SoundShelf.Media.Artwork
  alias SoundShelf.Media.ChapterShape
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Metadata

  @type t :: %__MODULE__{
          codec: String.t(),
          demuxer: String.t(),
          sample_rate: pos_integer(),
          channels: pos_integer(),
          audio_hash: String.t(),
          expected_tags: map(),
          chapters: {:exactly, [map()]} | :absent | :preserved,
          artwork: :preserved | {:replace, map()},
          input_chapters: [map()],
          input_artwork: :none | :other | map() | nil
        }

  defstruct codec: nil,
            demuxer: nil,
            sample_rate: nil,
            channels: nil,
            audio_hash: nil,
            expected_tags: %{},
            chapters: nil,
            artwork: nil,
            input_chapters: [],
            input_artwork: nil

  # Builds the contract of one probed input file. The media is the input's
  # own probe, already owned by the operation for its input validation;
  # the constructor hashes the input's compressed audio once and measures
  # the input artwork once when the artwork is preserved. The chapters
  # shape is the intended chapter change and the artwork flavor is the
  # intended artwork change.
  @spec build(
          String.t(),
          map(),
          {:exactly, [map()]} | :absent | :preserved,
          :preserved | {:replace, map()},
          keyword()
        ) :: {:ok, t()} | {:error, atom()}
  def build(path, media, chapters, artwork, opts) do
    with {:ok, format} <- FFmpeg.supported_format(media),
         {:ok, audio_hash} <- FFmpeg.audio_stream_hash(path, format.demuxer, opts),
         {:ok, input_artwork} <- input_artwork(path, media, format.demuxer, artwork, opts) do
      {:ok,
       %__MODULE__{
         codec: format.codec,
         demuxer: format.demuxer,
         sample_rate: format.sample_rate,
         channels: format.channels,
         audio_hash: audio_hash,
         expected_tags: media.tags,
         chapters: chapters,
         artwork: artwork,
         input_chapters: ChapterShape.supported_chapters(media.chapters),
         input_artwork: input_artwork
       }}
    end
  end

  # The input artwork is measured only when it is preserved: a replaced
  # picture is compared against the supplied expectation instead, and the
  # input's own payload never enters that comparison.
  defp input_artwork(path, media, demuxer, :preserved, opts) do
    Artwork.preservation_expectation(media, path, demuxer, opts)
  end

  defp input_artwork(_path, _media, _demuxer, _artwork, _opts), do: {:ok, nil}

  # The remuxed output passes exactly these checks against the contract:
  # the same codec, container, sample rate and channel layout, the
  # compressed audio byte-identical, the same supported tags, the chapters
  # of the intended shape and the artwork of the intended flavor.
  @spec check(t(), String.t(), keyword()) :: :ok | {:error, atom()}
  def check(contract, path, opts) do
    with {:ok, media} <- FFmpeg.probe_candidate(path, opts),
         :ok <- FFmpeg.check_candidate_codec(media, contract),
         :ok <- FFmpeg.check_candidate_layout(media, contract),
         :ok <- check_audio_hash(path, contract, opts),
         :ok <- Metadata.check_remuxed_tags(media.tags, contract.expected_tags),
         :ok <- check_chapters(media.chapters, contract) do
      check_artwork(media, path, contract, opts)
    end
  end

  # The output's compressed audio is hashed once and compared against the
  # input's hash: identical hashes prove the copy kept the audio bytes
  # exactly, which a partial decode within a loudness window never could.
  defp check_audio_hash(path, contract, opts) do
    with {:ok, hash} <- FFmpeg.audio_stream_hash(path, contract.demuxer, opts) do
      if hash == contract.audio_hash, do: :ok, else: {:error, :audio_mismatch}
    end
  end

  defp check_chapters(actual, %{chapters: {:exactly, plan}}) do
    ChapterShape.check_remuxed_chapters(actual, plan)
  end

  defp check_chapters(actual, %{chapters: :absent}) do
    case actual do
      [] -> :ok
      nil -> :ok
      _chapters -> {:error, :chapter_mismatch}
    end
  end

  defp check_chapters(actual, %{chapters: :preserved, input_chapters: expected}) do
    ChapterShape.check_copied_chapters(actual, expected)
  end

  defp check_artwork(media, path, %{artwork: :preserved} = contract, opts) do
    Artwork.check_preserved_artwork(media, path, contract.input_artwork, contract.demuxer, opts)
  end

  defp check_artwork(media, path, %{artwork: {:replace, expectation}} = contract, opts) do
    # The replacement comparison is the artwork module's own supported
    # picture check against the supplied expectation.
    Artwork.check_artwork(
      media,
      path,
      %{expected_artwork: expectation, demuxer: contract.demuxer},
      opts
    )
  end
end
