defmodule SoundShelf.HLS.Playlist do
  @moduledoc """
  Validates one fetched playlist body into a checked representation.

  This module is the single boundary where remote bytes become playlist
  data for `SoundShelf.HLS.Client`. It performs the deterministic checks
  first — UTF-8 shape and unsupported tag families — before the locked
  `HLS` parser runs, then requires the parsed manifest and every line,
  segment and key attribute to have a fixed shape.

  An accepted body produces a `SoundShelf.HLS.Playlist` whose `lines` are
  all `HLS.M3ULine` structs and whose `segments` are all `HLS.Segment`
  structs with binary URIs. A rejected body produces a fixed reason; no
  reason contains playlist content, a URL, a host or a key.
  """

  alias HLS.M3ULine
  alias HLS.Manifest
  alias HLS.Segment

  # Tag families that must not reach the locked parser's builders. The first
  # two are the parser's own master-manifest triggers: seeing one runs
  # variant/rendition builders this client does not support. The rest are
  # segment features this client rejects outright.
  @rejected_tag_families ~w[
    EXT-X-MEDIA
    EXT-X-STREAM-INF
    EXT-X-MAP
    EXT-X-BYTERANGE
    EXT-X-DISCONTINUITY
  ]

  # The locked parser's own line-tag pattern, so this screen classifies a
  # line exactly as `HLS.M3ULine.build/1` would.
  @line_tag_pattern ~r/#(?:-X-)?([^:]+):?(.*)$/

  @enforce_keys [:lines, :segments]
  defstruct [:lines, :segments]

  @type t :: %__MODULE__{lines: [M3ULine.t()], segments: [Segment.t()]}

  @doc """
  Parses and validates one playlist body.

  Returns `{:ok, playlist}` for a supported ended media playlist or
  `{:error, reason}` with a fixed reason:

  - `:invalid_playlist` — the body is not text, not UTF-8, does not parse
    cleanly, or parses to an unsound structure.
  - `:unsupported_playlist` — the body parses but uses a master-playlist or
    segment feature this client does not support, or violates the shape
    policy (vod ended playlist with a bounded segment count).
  """
  @spec parse(term(), pos_integer()) ::
          {:ok, t()} | {:error, :invalid_playlist | :unsupported_playlist}
  def parse(body, max_segments)

  def parse(body, max_segments) when is_binary(body) and is_integer(max_segments) do
    with true <- String.valid?(body) or {:error, :invalid_playlist},
         :ok <- supported_tag_families(body),
         {:ok, manifest} <- parse_manifest(body) do
      validate_manifest(manifest, max_segments)
    end
  end

  def parse(_body, _max_segments), do: {:error, :invalid_playlist}

  defp supported_tag_families(body) do
    if body |> String.split(~r/\r?\n/, trim: true) |> Enum.any?(&rejected_tag?/1) do
      {:error, :unsupported_playlist}
    else
      :ok
    end
  end

  defp rejected_tag?(line) do
    case Regex.run(@line_tag_pattern, line) do
      [_line, tag_name, _value] -> tag_name in @rejected_tag_families
      _no_tag -> false
    end
  end

  defp parse_manifest(body) do
    {:ok, HLS.parse(body)}
  rescue
    # Every raise reachable on the screened media path, by source site:
    # `nil.value` in HLS.Segment.build (a chunk with no URI line) raises
    # BadMapError, `M3ULine.get_float_attribute(nil)` (a chunk with no
    # EXTINF) raises FunctionClauseError, and `[k, v] = String.split(pair)`
    # plus `find_int`'s `{num, ""} = Float.parse(value)` raise MatchError.
    # The parser's only `raise` is RuntimeError in HLS.Variant.build, which
    # the tag screen above makes unreachable: the two master triggers are
    # refused before this point. If a screen regression ever let a variant
    # through, that raise must escape as the bug it is, not be laundered
    # into :invalid_playlist. The UTF-8 gate removes the String.split/Regex
    # raise paths for malformed bytes.
    _error in [BadMapError, FunctionClauseError, MatchError] ->
      {:error, :invalid_playlist}
  end

  defp validate_manifest(%Manifest{} = manifest, max_segments) do
    cond do
      not supported_shape?(manifest, max_segments) ->
        {:error, :unsupported_playlist}

      not sound_structure?(manifest) ->
        {:error, :invalid_playlist}

      unsupported_segments?(manifest.segments) ->
        {:error, :unsupported_playlist}

      true ->
        {:ok, %__MODULE__{lines: manifest.lines, segments: manifest.segments}}
    end
  end

  defp validate_manifest(_manifest, _max_segments), do: {:error, :invalid_playlist}

  defp supported_shape?(
         %Manifest{
           type: :vod,
           end_list: true,
           x_map: nil,
           lines: lines,
           segments: segments
         },
         max_segments
       ),
       do: is_list(lines) and is_list(segments) and length(segments) in 1..max_segments

  defp supported_shape?(_manifest, _max_segments), do: false

  defp sound_structure?(%Manifest{} = manifest) do
    Enum.all?(manifest.lines, &valid_line?/1) and
      numeric_fields?(manifest) and
      Enum.all?(manifest.segments, &valid_segment?/1)
  end

  defp valid_line?(%M3ULine{
         type: type,
         tag_name: tag_name,
         value: value,
         attributes: attributes,
         raw: raw
       })
       when type in [:tag, :uri] and is_binary(value) and is_binary(raw) and
              (is_binary(tag_name) or is_nil(tag_name)) and is_map(attributes) do
    Enum.all?(attributes, fn {key, value} -> is_binary(key) and is_binary(value) end)
  end

  defp valid_line?(_line), do: false

  defp numeric_fields?(%Manifest{} = manifest) do
    [
      manifest.version,
      manifest.target_duration,
      manifest.media_sequence,
      manifest.discontinuity_sequence
    ]
    |> Enum.all?(fn field -> is_nil(field) or is_integer(field) end)
  end

  defp valid_segment?(%Segment{uri: uri, duration: duration})
       when is_binary(uri) and (is_nil(duration) or is_number(duration)),
       do: true

  defp valid_segment?(_segment), do: false

  defp unsupported_segments?(segments) do
    Enum.any?(segments, fn segment ->
      segment.byte_range != nil or segment.discontinuity
    end)
  end
end
