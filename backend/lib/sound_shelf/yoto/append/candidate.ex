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
  already validated it: a positive numeric duration, the per-track byte
  ceiling and a usable stable transcode hash apply to every returned track,
  and a candidate built on invalid media must never exist.
  """

  alias SoundShelf.Yoto.Append.Projection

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
    case build_many(card, [%{title: title, media: media}]) do
      {:ok, candidate} ->
        chapter = hd(candidate.chapters)
        track = hd(chapter["tracks"])

        {:ok,
         %{
           projection: candidate.projection,
           payload: candidate.payload,
           chapter_key: chapter["key"],
           track_reference: track["trackUrl"],
           digest: candidate.digest,
           chapters: candidate.chapters,
           suffix: candidate.suffix
         }}

      error ->
        error
    end
  end

  def build(_card, _media, _title), do: {:error, :invalid_media}

  @doc """
  Builds one candidate whose ordered suffix contains every new part.

  Chapter keys are allocated against both the existing target and the keys
  already allocated within this suffix, so a many-part append can never
  collide with itself. Capacity counts every occurrence, including repeated
  transcode URLs.
  """
  @spec build_many(map(), [%{title: String.t(), media: map()}]) ::
          {:ok, map()} | {:error, refusal()}
  def build_many(card, parts) when is_map(card) and is_list(parts) and parts != [] do
    with true <- Enum.all?(parts, &valid_part?/1),
         :ok <- validate_media_list(parts),
         {:ok, projection} <- Projection.extract(card),
         {:ok, measurement} <- Projection.measure(projection),
         media_list = Enum.map(parts, & &1.media),
         :ok <- Projection.fits_many?(measurement, media_list) do
      existing_keys = projection |> Projection.chapters() |> Enum.map(& &1["key"])
      {chapters, suffix} = allocate_chapters(parts, existing_keys)

      {:ok,
       %{
         projection: projection,
         payload: Projection.build_payload(projection, card["cardId"], chapters),
         digest: Projection.digest(projection),
         chapters: chapters,
         suffix: suffix
       }}
    else
      false -> {:error, :invalid_media}
      {:error, :invalid_media} -> {:error, :invalid_media}
      {:error, code} -> {:error, code}
    end
  end

  def build_many(_card, _parts), do: {:error, :invalid_media}

  defp valid_part?(%{title: title, media: media}) when is_binary(title) and is_map(media),
    do: true

  defp valid_part?(_part), do: false

  defp validate_media_list(parts) do
    if Enum.all?(parts, &(validate_media(&1.media) == :ok)) do
      :ok
    else
      {:error, :invalid_media}
    end
  end

  defp allocate_chapters(parts, existing_keys) do
    {chapters, suffix, _used_keys} =
      Enum.reduce(parts, {[], [], existing_keys}, fn part, {chapters, suffix, used_keys} ->
        key = Projection.chapter_key(used_keys)
        chapter = Projection.new_chapter(key, part.title, part.media)
        track_reference = IO.iodata_to_binary(["yoto:#", part.media.transcoded_sha256])
        evidence = [key, part.title, "01", part.title, track_reference]

        {[chapter | chapters], [evidence | suffix], [key | used_keys]}
      end)

    {Enum.reverse(chapters), Enum.reverse(suffix)}
  end

  # Returned tracks revalidate against the positive-duration rule and the
  # per-track byte ceiling. The reference hash must be a usable stable
  # transcode hash.
  defp validate_media(media) do
    with duration when is_number(duration) <- Map.get(media, :duration),
         true <- duration > 0,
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
