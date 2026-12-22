defmodule SoundShelf.Yoto.Append.Candidate do
  @moduledoc """
  Builds the one write candidate of an append, or refuses before any write.

  The builder is pure: it never performs network, filesystem or database
  work, so a refusal can never produce a playlist write. Given the canonical
  card of the final pre-write read, the validated transcode media and the
  bounded book title, it extracts the writable projection, measures every
  existing track occurrence, applies the capacity ceilings inclusively,
  chooses the noncolliding chapter key and assembles the complete update
  body with its verification evidence.

  The transcode media is revalidated here even though the client boundary
  already validated it: the strict under-one-hour rule applies to the
  returned track, and a candidate built on invalid media must never exist.
  """

  alias SoundShelf.Yoto.Append.Projection

  @max_duration_seconds 3_600
  @max_file_size 100_000_000
  @transcoded_hash_pattern ~r/\A(?:[A-Za-z0-9_-]{43}|[A-Fa-f0-9]{64})\z/

  @type candidate :: %{
          projection: Projection.projection(),
          payload: map(),
          chapter_key: String.t(),
          track_reference: String.t(),
          digest: String.t()
        }

  @type refusal ::
          :target_shape
          | :target_unmeasurable
          | :target_unsupported
          | :target_full
          | :invalid_media

  @doc """
  Builds the write candidate of one canonical card, or the refusal code.

  `card` is the decoded canonical detail of the final pre-write read and
  `media` the validated transcode result of the new track. The book title
  must already be bounded to the playlist-title length.
  """
  @spec build(map(), map(), String.t()) :: {:ok, candidate()} | {:error, refusal()}
  def build(card, media, title) when is_map(card) and is_map(media) and is_binary(title) do
    with :ok <- validate_media(media),
         {:ok, projection} <- Projection.extract(card),
         {:ok, measurement} <- Projection.measure(projection),
         :ok <- Projection.fits?(measurement, media.duration, media.fileSize) do
      chapter_key =
        projection |> Projection.chapters() |> Enum.map(& &1["key"]) |> Projection.chapter_key()

      chapter = Projection.new_chapter(chapter_key, title, media)

      {:ok,
       %{
         projection: projection,
         payload: Projection.build_payload(projection, card["cardId"], chapter),
         chapter_key: chapter_key,
         track_reference: "yoto:#" <> media.transcoded_sha256,
         digest: Projection.digest(projection)
       }}
    end
  end

  def build(_card, _media, _title), do: {:error, :invalid_media}

  # The returned track revalidates against the strict new-track duration
  # rule and the per-track byte ceiling: exactly one hour, a missing or
  # malformed measurement and every other invalid value refuse the
  # candidate. The reference hash must be a usable stable transcode hash.
  defp validate_media(media) do
    with duration when is_number(duration) <- Map.get(media, :duration),
         true <- duration > 0 and duration < @max_duration_seconds,
         file_size when is_integer(file_size) <- Map.get(media, :fileSize),
         true <- file_size > 0 and file_size <= @max_file_size,
         hash when is_binary(hash) <- Map.get(media, :transcoded_sha256),
         true <- Regex.match?(@transcoded_hash_pattern, hash),
         channels when is_binary(channels) <- Map.get(media, :channels),
         format when is_binary(format) <- Map.get(media, :format) do
      :ok
    else
      _invalid -> {:error, :invalid_media}
    end
  end
end
