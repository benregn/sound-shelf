defmodule SoundShelf.Yoto.Append.Projection.Measurement do
  @moduledoc """
  The measured playlist occupancy used by the capacity oracle.

  `occurrences` counts every chapter-track occurrence, `duration` is the
  conservative total in seconds, and `bytes` is the summed track byte size.
  """

  defstruct occurrences: 0, duration: 0, bytes: 0

  @type t :: %__MODULE__{
          occurrences: non_neg_integer(),
          duration: number(),
          bytes: non_neg_integer()
        }
end

defmodule SoundShelf.Yoto.Append.Projection do
  @moduledoc """
  The writable projection of an owned Yoto playlist and its capacity oracle.

  The projection is everything SoundShelf may send back in an update: the
  title, the ordered chapters, the playback settings and the metadata of the
  canonical read. Provider-managed top-level fields (`userId`, `createdAt`,
  `updatedAt`, `deleted`) never enter it. Within content only the proven
  writable keys — `chapters`, `playbackType` and `config` — are projected;
  chapters, tracks and metadata pass through as read, because the spike
  proved that projection round-trips exactly.

  The capacity oracle measures the actual candidate: every existing track
  occurrence, including repeated references, from the canonical chapter
  data — never the provider-derived `metadata.media` aggregate, which sums
  unique track URLs. Provider durations are integral seconds whose precision
  is not conservative, so each integral occurrence contributes an upper
  bound of `duration + 1` seconds. Missing or untrustworthy measurements,
  references that are not stable `yoto:#` track URLs, and per-track byte
  ceiling violations are refusals, never estimates.

  Duration addition is bounded: huge finite measurements are valid media,
  but mixed integer/float addition can raise before any comparison, and
  large floats can overflow when added. Every duration total therefore
  saturates to the over-capacity sentinel `@max_playlist_duration + 1`
  instead of ever adding operands that individually exceed the inclusive
  ceiling. Totals up through the ceiling are exact.

  The comparison digest covers the normalized projection minus the numeric
  fields the provider derives or normalizes — `duration`, `fileSize` and
  `metadata.media` — so verification compares preservation, not provider
  rounding. It is a compact bounded evidence value: no payload, credential
  or signed URL is ever part of it.
  """

  alias SoundShelf.Yoto.Append.Projection.Measurement

  @max_tracks 100
  @max_playlist_duration 18_000
  @max_playlist_bytes 500_000_000
  @max_track_bytes 100_000_000
  @title_length 140

  @track_reference_prefix "yoto:#"

  @type projection :: %{String.t() => term()}
  @type measurement :: Measurement.t()

  @doc """
  Extracts the writable projection of one decoded canonical card.

  Structural requirements are strict: a nonblank title, a chapters list of
  chapter maps whose tracks are lists of track maps, a content object and a
  metadata object. Every track reference must be a stable `yoto:#` URL: any
  other shape cannot be proven preservable and refuses the target. Unknown
  fields pass through rather than refusing for unfamiliarity.
  """
  @spec extract(map()) :: {:ok, projection()} | {:error, :target_shape}
  def extract(card) when is_map(card) do
    with {:ok, title} <- projection_title(card),
         {:ok, content} <- projection_content(card),
         {:ok, metadata} <- projection_metadata(card),
         :ok <- references_stable(content) do
      {:ok, %{"title" => title, "content" => content, "metadata" => metadata}}
    end
  end

  def extract(_card), do: {:error, :target_shape}

  defp projection_title(card) do
    case Map.get(card, "title") do
      title when is_binary(title) ->
        if String.trim(title) != "" and codepoint_length(title) <= @title_length do
          {:ok, title}
        else
          {:error, :target_shape}
        end

      _missing_or_invalid ->
        {:error, :target_shape}
    end
  end

  defp projection_content(card) do
    case Map.get(card, "content") do
      content when is_map(content) ->
        chapters = Map.get(content, "chapters")

        if is_list(chapters) and Enum.all?(chapters, &preservable_chapter?/1) do
          {:ok, project_content_keys(content)}
        else
          {:error, :target_shape}
        end

      _missing_or_invalid ->
        {:error, :target_shape}
    end
  end

  defp project_content_keys(content) do
    for key <- ["chapters", "playbackType", "config"], Map.has_key?(content, key), into: %{} do
      {key, Map.get(content, key)}
    end
  end

  defp preservable_chapter?(chapter) when is_map(chapter) do
    case Map.get(chapter, "tracks") do
      tracks when is_list(tracks) -> Enum.all?(tracks, &is_map/1)
      _missing_or_invalid -> false
    end
  end

  defp preservable_chapter?(_chapter), do: false

  defp projection_metadata(card) do
    case Map.get(card, "metadata") do
      metadata when is_map(metadata) -> {:ok, metadata}
      _missing_or_invalid -> {:error, :target_shape}
    end
  end

  defp references_stable(content) do
    if content |> tracks() |> Enum.all?(&stable_reference?/1) do
      :ok
    else
      {:error, :target_shape}
    end
  end

  defp stable_reference?(track) do
    case Map.get(track, "trackUrl") do
      url when is_binary(url) -> String.starts_with?(url, @track_reference_prefix)
      _missing_or_invalid -> false
    end
  end

  @doc """
  Measures every existing track occurrence of one projection.

  Each occurrence needs a positive numeric duration and a positive integer
  byte size within the per-track byte ceiling. Occurrences are counted
  independently, so a repeated reference contributes its conservative
  duration and its bytes once per occurrence. An empty playlist measures
  zero: it is a valid destination, never an unmeasurable one.
  """
  @spec measure(projection()) ::
          {:ok, measurement()} | {:error, :target_unmeasurable | :target_unsupported}
  def measure(projection) do
    projection
    |> content()
    |> tracks()
    |> measure_occurrences()
  end

  defp measure_occurrences(occurrences) do
    occurrences
    |> Enum.reduce_while({:ok, %Measurement{}}, fn track, {:ok, %Measurement{} = acc} ->
      case measure_track(track) do
        {:ok, duration, bytes} ->
          {:cont,
           {:ok,
            %Measurement{
              acc
              | occurrences: acc.occurrences + 1,
                duration: bounded_duration_total(acc.duration, duration),
                bytes: acc.bytes + bytes
            }}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
    |> then(fn
      {:ok, acc} when acc.occurrences > @max_tracks -> {:error, :target_unsupported}
      result -> result
    end)
  end

  defp measure_track(track) do
    with {:ok, duration} <- conservative_duration(Map.get(track, "duration")),
         {:ok, bytes} <- track_bytes(Map.get(track, "fileSize")),
         :ok <- within_track_bytes(bytes) do
      {:ok, duration, bytes}
    end
  end

  # Provider durations are integral seconds whose precision is not
  # conservative: a 1.8-second source read back as 1. An integral reading
  # therefore contributes its upper bound of duration + 1; a non-integral
  # reading is already precise enough to use as-is.
  defp conservative_duration(duration) when is_integer(duration) and duration > 0 do
    {:ok, duration + 1}
  end

  defp conservative_duration(duration) when is_float(duration) and duration > 0 do
    {:ok, duration}
  end

  defp conservative_duration(_duration), do: {:error, :target_unmeasurable}

  defp track_bytes(bytes) when is_integer(bytes) and bytes > 0, do: {:ok, bytes}
  defp track_bytes(_bytes), do: {:error, :target_unmeasurable}

  defp within_track_bytes(bytes) when bytes <= @max_track_bytes, do: :ok
  defp within_track_bytes(_bytes), do: {:error, :target_unsupported}

  @doc """
  Whether one returned transcode result is valid as a new track occurrence.

  This validation belongs to the capacity oracle because playlist capacity
  is meaningless for malformed provider numerics or an unstable reference.
  """
  @spec valid_new_media?(term()) :: boolean()
  def valid_new_media?(media) when is_map(media) do
    duration = Map.get(media, :duration)
    bytes = Map.get(media, :fileSize)
    reference = Map.get(media, :transcoded_sha256)

    is_number(duration) and duration > 0 and
      is_integer(bytes) and bytes > 0 and bytes <= @max_track_bytes and
      is_binary(reference) and
      Regex.match?(~r/\A(?:[A-Za-z0-9_-]{43}|[A-Fa-f0-9]{64})\z/, reference) and
      is_binary(Map.get(media, :channels)) and is_binary(Map.get(media, :format))
  end

  def valid_new_media?(_media), do: false

  @doc """
  Measures a list of new track media as occurrences, including repeated
  transcode references. Every entry must already be a valid returned media
  shape; malformed input is `:invalid_media` rather than a capacity estimate.
  """
  @spec measure_new([map()]) :: {:ok, measurement()} | {:error, :invalid_media}
  def measure_new(media_list) when is_list(media_list) do
    if Enum.all?(media_list, &valid_new_media?/1) do
      {:ok,
       %Measurement{
         occurrences: length(media_list),
         duration:
           Enum.reduce(media_list, 0, fn media, acc ->
             bounded_duration_total(acc, conservative_new_duration(media.duration))
           end),
         bytes: Enum.reduce(media_list, 0, fn media, acc -> acc + media.fileSize end)
       }}
    else
      {:error, :invalid_media}
    end
  end

  @doc """
  Whether the candidate playlist still fits after a list of new occurrences.
  """
  @spec fits_many?(measurement(), [map()]) :: :ok | {:error, :target_full | :invalid_media}
  def fits_many?(measurement, media_list) when is_list(media_list) do
    with {:ok, addition} <- measure_new(media_list) do
      cond do
        measurement.occurrences + addition.occurrences > @max_tracks ->
          {:error, :target_full}

        bounded_duration_total(measurement.duration, addition.duration) > @max_playlist_duration ->
          {:error, :target_full}

        measurement.bytes + addition.bytes > @max_playlist_bytes ->
          {:error, :target_full}

        true ->
          :ok
      end
    end
  end

  @doc """
  Whether the candidate playlist still fits after one new track occurrence.

  The ceilings are inclusive: 100 track occurrences, 18,000 seconds and
  500,000,000 bytes in total. The new occurrence contributes the same
  conservative duration upper bound as existing occurrences and its exact
  transcoded byte size. A candidate that cannot fit is `:target_full`; the
  measurement already proved the existing playlist itself is supported.
  """
  @spec fits?(measurement(), number(), pos_integer()) :: :ok | {:error, :target_full}
  def fits?(measurement, new_duration, new_bytes)
      when is_number(new_duration) and is_integer(new_bytes) and new_bytes > 0 do
    conservative_new = conservative_new_duration(new_duration)

    cond do
      measurement.occurrences + 1 > @max_tracks ->
        {:error, :target_full}

      bounded_duration_total(measurement.duration, conservative_new) > @max_playlist_duration ->
        {:error, :target_full}

      measurement.bytes + new_bytes > @max_playlist_bytes ->
        {:error, :target_full}

      true ->
        :ok
    end
  end

  def fits?(_measurement, _new_duration, _new_bytes), do: {:error, :target_full}

  defp conservative_new_duration(duration) when is_integer(duration), do: duration + 1
  defp conservative_new_duration(duration) when is_float(duration), do: duration

  # No duration addition ever happens unless both operands are within the
  # inclusive playlist ceiling, where the sum is small and exactly
  # representable. Anything over the ceiling saturates to one sentinel.
  defp bounded_duration_total(total, contribution) do
    if total > @max_playlist_duration or contribution > @max_playlist_duration do
      @max_playlist_duration + 1
    else
      sum = total + contribution
      if sum > @max_playlist_duration, do: @max_playlist_duration + 1, else: sum
    end
  end

  @doc """
  The noncolliding key of the appended chapter.

  Keys sort nowhere: ordering is array order. The chosen key is one more
  than the highest numeric key in use, zero-padded to two digits below one
  hundred, scanning upward until no existing key collides. Non-numeric keys
  never contribute to the base but still collide.
  """
  @spec chapter_key([term()]) :: String.t()
  def chapter_key(existing_keys) when is_list(existing_keys) do
    highest =
      existing_keys
      |> Enum.map(&numeric_key/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.max(fn -> 0 end)

    first_free_key(existing_keys, highest + 1)
  end

  defp numeric_key(key) when is_binary(key) do
    if Regex.match?(~r/\A\d+\z/, key), do: String.to_integer(key), else: nil
  end

  defp numeric_key(_key), do: nil

  defp first_free_key(existing_keys, candidate) do
    key = format_key(candidate)

    if key in existing_keys do
      first_free_key(existing_keys, candidate + 1)
    else
      key
    end
  end

  defp format_key(number) when number < 100,
    do: number |> Integer.to_string() |> String.pad_leading(2, "0")

  defp format_key(number), do: Integer.to_string(number)

  @doc """
  Builds the one appended chapter with its single audio track.

  The shape mirrors the proven provider round-trip: stable `yoto:#` track
  reference, transcode media values, explicit null display and ambient
  members, and the bounded book title as the chapter and track title.
  """
  @spec new_chapter(String.t(), String.t(), map()) :: map()
  def new_chapter(key, title, media) when is_binary(key) and is_binary(title) and is_map(media) do
    track = %{
      "key" => "01",
      "title" => title,
      "trackUrl" => @track_reference_prefix <> media.transcoded_sha256,
      "overlayLabel" => "1",
      "duration" => media.duration,
      "fileSize" => media.fileSize,
      "channels" => media.channels,
      "format" => media.format,
      "type" => "audio",
      "display" => nil,
      "ambient" => nil
    }

    %{
      "key" => key,
      "title" => title,
      "tracks" => [track],
      "display" => %{"icon16x16" => nil},
      "duration" => media.duration,
      "fileSize" => media.fileSize,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  @doc """
  Builds the complete update body: the projection plus the appended chapter.

  The body carries only `cardId`, `title`, `content` and `metadata` —
  provider-managed top-level fields are never sent. `metadata.media` is
  recomputed the way the provider derives it: sums over unique track URLs,
  existing occurrences contributing their canonical values and the new
  track its transcoded values. The chapter array is the existing order plus
  the new chapter at the end; nothing else moves.
  """
  @spec build_payload(projection(), String.t(), map() | [map()]) :: map()
  # The five-byte shape is enforced structurally here so no caller can even
  # build a create-shaped payload; the write boundary revalidates it.
  def build_payload(projection, card_id, new_chapters)
      when is_binary(card_id) and byte_size(card_id) == 5 do
    chapters = chapters(projection) ++ List.wrap(new_chapters)

    content =
      projection
      |> content()
      |> Map.put("chapters", chapters)

    metadata =
      projection
      |> metadata()
      |> Map.put("media", unique_media(chapters))

    %{
      "cardId" => card_id,
      "title" => projection["title"],
      "content" => content,
      "metadata" => metadata
    }
  end

  @doc """
  Derives playlist media metadata over unique track URLs, not occurrences.

  The first occurrence of each stable reference contributes its canonical
  duration and byte values. This is the provider's metadata calculation,
  shared by create and update payload shapes; it is never a capacity oracle.
  """
  @spec unique_media([map()]) :: %{String.t() => number()}
  def unique_media(chapters) when is_list(chapters) do
    unique_tracks =
      chapters
      |> Enum.flat_map(&(Map.get(&1, "tracks") || []))
      |> Enum.uniq_by(&Map.get(&1, "trackUrl"))

    %{
      "duration" =>
        Enum.reduce(unique_tracks, 0, fn track, acc ->
          acc + number(Map.get(track, "duration"))
        end),
      "fileSize" =>
        Enum.reduce(unique_tracks, 0, fn track, acc ->
          acc + number(Map.get(track, "fileSize"))
        end)
    }
  end

  defp number(value) when is_number(value), do: value
  defp number(_value), do: 0

  @doc """
  The compact digest of one projection for write verification.

  Normalization drops the numeric fields the provider derives or normalizes
  — every `duration` and `fileSize` member at any level, and the whole
  `metadata.media` aggregate — then hashes the canonical term
  representation. What remains is the preservation contract: ordered chapter
  and track identity, references, titles, display, playback settings, cover
  and metadata.
  """
  @spec digest(projection()) :: String.t()
  def digest(projection) do
    normalized =
      projection
      |> strip_tolerant_numerics()
      |> update_in_if_present(["metadata"], &Map.delete(&1, "media"))

    :sha256
    |> :crypto.hash(:erlang.term_to_binary(normalized))
    |> Base.encode16(case: :lower)
  end

  defp strip_tolerant_numerics(term) when is_map(term) do
    for {key, value} <- term, key not in ["duration", "fileSize"], into: %{} do
      {key, strip_tolerant_numerics(value)}
    end
  end

  defp strip_tolerant_numerics(term) when is_list(term) do
    Enum.map(term, &strip_tolerant_numerics/1)
  end

  defp strip_tolerant_numerics(term), do: term

  defp update_in_if_present(term, [key], fun) when is_map(term) do
    if Map.has_key?(term, key), do: Map.update!(term, key, fun), else: term
  end

  @doc """
  Re-derives the projection of the original chapters from a canonical re-read.

  Verification reads the card after the write: the first `count` chapters
  are the original projection basis, because the append is always the one
  last chapter. Extraction applies the same structural rules as the
  pre-write read, so both digests describe the same normalization.
  """
  @spec extract_prefix(map(), non_neg_integer()) :: {:ok, projection()} | {:error, :target_shape}
  def extract_prefix(card, count) when is_map(card) and is_integer(count) and count >= 0 do
    case extract(card) do
      {:ok, projection} ->
        chapters = chapters(projection)

        if length(chapters) >= count do
          {:ok, put_in(projection, ["content", "chapters"], Enum.take(chapters, count))}
        else
          {:error, :target_shape}
        end

      error ->
        error
    end
  end

  @doc "The ordered chapters of one projection."
  @spec chapters(projection()) :: [map()]
  def chapters(projection), do: content(projection)["chapters"] || []

  @doc "Whether one track list contains the exact stable track reference."
  @spec track_reference?([term()], String.t()) :: boolean()
  def track_reference?(tracks, expected_reference) when is_list(tracks) do
    Enum.any?(tracks, fn
      %{"trackUrl" => url} -> url == expected_reference
      _other -> false
    end)
  end

  def track_reference?(_tracks, _expected_reference), do: false

  @doc "The content object of one projection."
  @spec content(projection()) :: map()
  def content(projection), do: projection["content"] || %{}

  @doc "The metadata object of one projection."
  @spec metadata(projection()) :: map()
  def metadata(projection), do: projection["metadata"] || %{}

  defp tracks(content) do
    Enum.flat_map(content["chapters"] || [], &(Map.get(&1, "tracks") || []))
  end

  defp codepoint_length(text), do: text |> String.codepoints() |> length()
end
