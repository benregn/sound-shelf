defmodule SoundShelf.HLS.Manifest do
  @moduledoc """
  Parses one bounded, completed media playlist into an acquisition plan.

  The parser is pure. It never fetches anything, never resolves a name and
  never touches the network. It reads exactly the snapshot that was fetched,
  so an acquisition cannot drift to a different playlist.

  Only the shape of the observed recording is supported:

    * a version 3 media playlist, not a master playlist, with an
      `EXT-X-ENDLIST`, so the recording is complete;
    * media segments with a finite positive `EXTINF` duration;
    * optionally one `AES-128` key with an explicit IV and the identity key
      format in its first version.

  The key tag may only carry the attributes the acquisition understands
  (`METHOD`, `URI`, `IV`, `KEYFORMAT` and `KEYFORMATVERSIONS`). Any other
  attribute is refused while the tag is read instead of being collected and
  ignored.

  Everything that changes what has to be acquired is refused instead of being
  ignored: master playlists and alternate renditions, key rotation, implicit
  IVs, initialization maps, byte ranges, discontinuities and every tag the
  parser does not know. Comments and descriptive tags are ignored, but they
  still have to carry the exact syntax the standard gives them.

  The parser does not look at the container of a segment. The acquisition
  probes the codec of what it downloaded.

  ## Results and diagnostics

  The successful plan holds the segment and key URLs, which can carry a signed
  token. It is internal data and must never be logged, returned to a client or
  shown in a user visible message.

  The error reasons are plain atoms. They never contain a URL, a host, a key, a
  token or a path, so they are safe to record.
  """

  alias SoundShelf.HLS.HTTP.Destination

  # The same finite playlist size the transport allows. The parser refuses a
  # larger snapshot on its own, so it stays bounded even when it is called
  # with a body from somewhere else.
  @max_manifest_bytes 1_048_576
  @supported_version 3

  # The quote character that surrounds a quoted attribute value.
  @quote 34

  # The only attributes of an `EXT-X-KEY` tag the acquisition understands. Any
  # other attribute is refused instead of being collected and ignored.
  @supported_attributes ~w(IV KEYFORMAT KEYFORMATVERSIONS METHOD URI)

  @type reason ::
          :empty_manifest
          | :manifest_too_large
          | :invalid_manifest
          | :unsupported_version
          | :master_playlist
          | :alternate_rendition
          | :live_playlist
          | :empty_playlist
          | :invalid_duration
          | :invalid_segment_uri
          | :invalid_key_uri
          | :unsupported_encryption
          | :unsupported_key_format
          | :unsupported_attribute
          | :implicit_iv
          | :invalid_iv
          | :key_rotation
          | :unsupported_map
          | :unsupported_byte_range
          | :unsupported_discontinuity
          | :unsupported_tag

  defmodule Segment do
    @moduledoc "One ordered media segment of the acquired snapshot."
    @type t :: %__MODULE__{duration: float(), uri: URI.t()}
    defstruct [:duration, :uri]
  end

  defmodule Encryption do
    @moduledoc "The single identity AES-128 key of the acquired snapshot."
    @type t :: %__MODULE__{iv: binary(), key_uri: URI.t(), method: :aes_128}
    defstruct [:iv, :key_uri, :method]
  end

  defmodule Plan do
    @moduledoc "The internal acquisition plan of one acquired snapshot."
    @type t :: %__MODULE__{
            encryption: Encryption.t() | nil,
            segments: [Segment.t()],
            total_duration: float(),
            version: pos_integer()
          }
    defstruct [:encryption, :segments, :total_duration, :version]
  end

  @doc """
  Parses one fetched media playlist snapshot.

  The `effective_url` is the URL the snapshot was finally fetched from, so a
  relative segment or key reference resolves against the location of the
  snapshot and not against the URL the acquisition started from.
  """
  @spec parse(binary(), URI.t()) :: {:ok, Plan.t()} | {:error, reason()}
  def parse(body, effective_url) when is_binary(body) and is_struct(effective_url, URI) do
    with :ok <- check_body(body),
         {:ok, state} <- read_lines(lines(body), effective_url, new_state()) do
      build_plan(state)
    end
  end

  def parse(_body, _effective_url), do: {:error, :invalid_manifest}

  # The body is checked before it is split, so an oversized snapshot never
  # reaches the line reader.
  defp lines(body) do
    body |> strip_bom() |> String.split("\n")
  end

  # Some servers put a byte order mark in front of the header. It carries no
  # meaning, so it is dropped before the first line is read.
  defp strip_bom(body) do
    case body do
      <<"\uFEFF", rest::binary>> -> rest
      _other -> body
    end
  end

  defp check_body(body) do
    cond do
      byte_size(body) > @max_manifest_bytes -> {:error, :manifest_too_large}
      not String.valid?(body) -> {:error, :invalid_manifest}
      String.trim(body) == "" -> {:error, :empty_manifest}
      true -> :ok
    end
  end

  defp new_state do
    %{
      encryption: nil,
      ended: false,
      header: false,
      key_tags: 0,
      lines: 0,
      pending_duration: nil,
      segments: [],
      version: nil
    }
  end

  defp read_lines([], _base, state), do: {:ok, state}

  defp read_lines([line | rest], base, state) do
    with {:ok, state} <- read_line(String.trim(line), base, state) do
      read_lines(rest, base, state)
    end
  end

  defp read_line("", _base, state), do: {:ok, state}

  defp read_line(_line, _base, %{ended: true}), do: {:error, :invalid_manifest}

  defp read_line(line, base, state) do
    state = %{state | lines: state.lines + 1}

    case classify(line) do
      {:tag, text} -> handle_tag(text, base, state)
      {:uri, reference} -> handle_uri(reference, base, state)
    end
  end

  # A comment is any line that starts with a hash but is not a tag.
  defp classify("#" <> text), do: {:tag, text}
  defp classify(reference), do: {:uri, reference}

  defp handle_tag(text, base, state) do
    if String.starts_with?(text, "EXT") do
      {name, value} = split_tag(text)
      handle_named_tag(name, value, base, state)
    else
      {:ok, state}
    end
  end

  # A tag without a value has no value at all, so a bare `EXTINF` is refused
  # instead of raising.
  defp split_tag(text) do
    case String.split(text, ":", parts: 2) do
      [name] -> {name, nil}
      [name, value] -> {name, value}
    end
  end

  defp handle_named_tag(name, value, base, state) do
    case name do
      "EXTM3U" -> handle_header(value, state)
      "EXT-X-VERSION" -> handle_version(value, state)
      "EXT-X-ENDLIST" -> handle_endlist(value, state)
      "EXT-X-KEY" -> handle_key(value, base, state)
      "EXTINF" -> handle_extinf(value, state)
      _other -> handle_acquisition_tag(name, value, state)
    end
  end

  # A tag that changes what has to be acquired is refused, not ignored.
  defp handle_acquisition_tag(name, value, state) do
    case name do
      "EXT-X-MAP" -> {:error, :unsupported_map}
      "EXT-X-BYTERANGE" -> {:error, :unsupported_byte_range}
      "EXT-X-DISCONTINUITY" -> {:error, :unsupported_discontinuity}
      "EXT-X-MEDIA" -> {:error, :alternate_rendition}
      "EXT-X-STREAM-INF" -> {:error, :master_playlist}
      "EXT-X-I-FRAME-STREAM-INF" -> {:error, :master_playlist}
      _other -> handle_descriptive_tag(name, value, state)
    end
  end

  # A descriptive tag says nothing about what has to be acquired, but it still
  # has to have the exact syntax the standard gives it.
  defp handle_descriptive_tag(name, value, state) do
    case name do
      "EXT-X-TARGETDURATION" -> require_value(value, state)
      "EXT-X-MEDIA-SEQUENCE" -> require_value(value, state)
      "EXT-X-PLAYLIST-TYPE" -> require_value(value, state)
      "EXT-X-DISCONTINUITY-SEQUENCE" -> require_value(value, state)
      "EXT-X-INDEPENDENT-SEGMENTS" -> require_no_value(value, state)
      "EXT-X-START" -> require_value(value, state)
      _other -> {:error, :unsupported_tag}
    end
  end

  defp require_value(value, state) when is_binary(value), do: {:ok, state}
  defp require_value(_value, _state), do: {:error, :invalid_manifest}

  defp require_no_value(nil, state), do: {:ok, state}
  defp require_no_value(_value, _state), do: {:error, :invalid_manifest}

  # The header has to be the first line of the snapshot and carries no value.
  defp handle_header(value, state) do
    cond do
      value != nil -> {:error, :invalid_manifest}
      state.header -> {:error, :invalid_manifest}
      state.lines != 1 -> {:error, :invalid_manifest}
      true -> {:ok, %{state | header: true}}
    end
  end

  defp handle_version(value, state) do
    cond do
      state.version != nil -> {:error, :invalid_manifest}
      value == to_string(@supported_version) -> {:ok, %{state | version: @supported_version}}
      true -> {:error, :unsupported_version}
    end
  end

  # The end list completes the snapshot and carries no value.
  defp handle_endlist(value, state) do
    cond do
      value != nil -> {:error, :invalid_manifest}
      state.ended -> {:error, :invalid_manifest}
      true -> {:ok, %{state | ended: true}}
    end
  end

  defp handle_extinf(value, state) do
    if state.pending_duration != nil do
      {:error, :invalid_manifest}
    else
      with {:ok, duration} <- parse_duration(value) do
        {:ok, %{state | pending_duration: duration}}
      end
    end
  end

  defp handle_uri(reference, base, state) do
    if state.pending_duration == nil do
      {:error, :invalid_manifest}
    else
      with {:ok, uri} <- resolve_url(base, reference, :invalid_segment_uri) do
        segment = %Segment{duration: state.pending_duration, uri: uri}
        {:ok, %{state | pending_duration: nil, segments: [segment | state.segments]}}
      end
    end
  end

  # Only one key for the whole snapshot, and it has to be declared before the
  # first segment, so every segment is encrypted the same way.
  defp handle_key(value, base, state) do
    cond do
      state.key_tags > 0 -> {:error, :key_rotation}
      state.segments != [] -> {:error, :unsupported_encryption}
      true -> build_encryption(value, base, state)
    end
  end

  defp build_encryption(value, base, state) do
    with {:ok, attributes} <- parse_attributes(value),
         :ok <- check_method(attributes),
         :ok <- check_key_format(attributes),
         {:ok, reference} <- fetch_attribute(attributes, "URI", :invalid_manifest),
         {:ok, iv_text} <- fetch_attribute(attributes, "IV", :implicit_iv),
         {:ok, iv} <- parse_iv(iv_text),
         {:ok, key_uri} <- resolve_url(base, reference, :invalid_key_uri) do
      encryption = %Encryption{iv: iv, key_uri: key_uri, method: :aes_128}

      {:ok, %{state | encryption: encryption, key_tags: state.key_tags + 1}}
    end
  end

  defp check_method(attributes) do
    case fetch_attribute(attributes, "METHOD", :unsupported_encryption) do
      {:ok, "AES-128"} -> :ok
      _other -> {:error, :unsupported_encryption}
    end
  end

  # The identity key format is the default, so the attribute may be absent.
  defp check_key_format(attributes) do
    case List.keyfind(attributes, "KEYFORMAT", 0) do
      nil -> check_key_format_version(attributes)
      {_name, "identity"} -> check_key_format_version(attributes)
      {_name, _other} -> {:error, :unsupported_key_format}
    end
  end

  # The identity key format has exactly one version.
  defp check_key_format_version(attributes) do
    case List.keyfind(attributes, "KEYFORMATVERSIONS", 0) do
      nil -> :ok
      {_name, "1"} -> :ok
      {_name, _other} -> {:error, :unsupported_key_format}
    end
  end

  defp fetch_attribute(attributes, name, missing_reason) do
    case List.keyfind(attributes, name, 0) do
      {_name, value} -> {:ok, value}
      nil -> {:error, missing_reason}
    end
  end

  defp parse_iv(text) when is_binary(text) do
    case Regex.run(~r/\A0[xX][0-9a-fA-F]{32}\z/, text) do
      [_match] -> {:ok, decode_hex(text)}
      nil -> {:error, :invalid_iv}
    end
  end

  defp parse_iv(_text), do: {:error, :invalid_iv}

  defp decode_hex(text) do
    text |> binary_part(2, byte_size(text) - 2) |> Base.decode16!(case: :mixed)
  end

  defp parse_duration(value) when is_binary(value) do
    with [text, _title] <- String.split(value, ",", parts: 2),
         number = String.trim(text),
         [_number] <- Regex.run(~r/\A\d+(?:\.\d+)?\z/, number),
         {duration, ""} <- Float.parse(number) do
      if duration > 0.0, do: {:ok, duration}, else: {:error, :invalid_duration}
    else
      _other -> {:error, :invalid_duration}
    end
  end

  defp parse_duration(_value), do: {:error, :invalid_duration}

  # A relative reference resolves against the effective URL of the snapshot.
  # The resolved URL has to pass the same destination policy as any other URL
  # the acquisition would fetch, but no name is resolved here.
  defp resolve_url(base, reference, reason) do
    with {:ok, merged} <- merge_url(base, reference),
         {:ok, uri} <- merged |> URI.to_string() |> Destination.parse_url() do
      {:ok, uri}
    else
      _other -> {:error, reason}
    end
  end

  defp merge_url(base, reference) do
    {:ok, URI.merge(base, reference)}
  rescue
    _error -> {:error, :invalid_manifest}
  end

  defp parse_attributes(value) when is_binary(value) do
    with {:ok, parts} <- split_attributes(value) do
      build_attributes(parts)
    end
  end

  defp parse_attributes(_value), do: {:error, :invalid_manifest}

  # Commas inside a quoted value belong to the value, so the split has to know
  # about the quotes.
  defp split_attributes(value), do: split_attributes(value, [], false, [])

  defp split_attributes(<<>>, current, false, parts),
    do: {:ok, Enum.reverse([to_text(current) | parts])}

  defp split_attributes(<<>>, _current, true, _parts), do: {:error, :invalid_manifest}

  defp split_attributes(<<@quote, rest::binary>>, current, in_quotes, parts),
    do: split_attributes(rest, [@quote | current], not in_quotes, parts)

  defp split_attributes(<<",", rest::binary>>, current, false, parts),
    do: split_attributes(rest, [], false, [to_text(current) | parts])

  defp split_attributes(<<char, rest::binary>>, current, in_quotes, parts),
    do: split_attributes(rest, [char | current], in_quotes, parts)

  defp to_text(current), do: current |> Enum.reverse() |> IO.iodata_to_binary()

  defp build_attributes(parts) do
    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, attributes} ->
      case add_attribute(attributes, part) do
        {:ok, attributes} -> {:cont, {:ok, attributes}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp add_attribute(attributes, part) do
    with {:ok, {name, value}} <- parse_attribute(part) do
      add_unique_attribute(attributes, name, value)
    end
  end

  defp add_unique_attribute(attributes, name, value) do
    if Enum.any?(attributes, fn {existing, _value} -> existing == name end) do
      {:error, :invalid_manifest}
    else
      {:ok, attributes ++ [{name, value}]}
    end
  end

  defp parse_attribute(part) do
    with [name, raw] <- part |> String.trim() |> String.split("=", parts: 2),
         attribute_name = name |> String.trim() |> String.upcase(),
         true <- valid_attribute_name?(attribute_name) do
      build_attribute(attribute_name, raw)
    else
      _other -> {:error, :invalid_manifest}
    end
  end

  # An attribute the acquisition does not know is refused while the tag is
  # read, so it is never collected and never ignored.
  defp build_attribute(name, raw) do
    if name in @supported_attributes do
      raw |> String.trim() |> attribute_value(name)
    else
      {:error, :unsupported_attribute}
    end
  end

  defp valid_attribute_name?(name) do
    name != "" and String.match?(name, ~r/\A[A-Za-z0-9_-]+\z/)
  end

  defp attribute_value(raw, name) do
    with {:ok, value} <- attribute_value(raw) do
      {:ok, {name, value}}
    end
  end

  defp attribute_value(<<@quote, rest::binary>>) do
    if String.ends_with?(rest, <<@quote>>) do
      value = binary_part(rest, 0, byte_size(rest) - 1)

      if String.contains?(value, <<@quote>>), do: {:error, :invalid_manifest}, else: {:ok, value}
    else
      {:error, :invalid_manifest}
    end
  end

  defp attribute_value(raw) do
    if raw != "" and not String.match?(raw, ~r/[\s,"]/) do
      {:ok, raw}
    else
      {:error, :invalid_manifest}
    end
  end

  defp build_plan(state) do
    segments = Enum.reverse(state.segments)

    cond do
      not state.header -> {:error, :invalid_manifest}
      state.version == nil -> {:error, :unsupported_version}
      not state.ended -> {:error, :live_playlist}
      state.pending_duration != nil -> {:error, :invalid_manifest}
      segments == [] -> {:error, :empty_playlist}
      true -> build_success(segments, state)
    end
  end

  defp build_success(segments, state) do
    with {:ok, total} <- total_duration(segments) do
      {:ok,
       %Plan{
         encryption: state.encryption,
         segments: segments,
         total_duration: total,
         version: state.version
       }}
    end
  end

  # The sum of the durations has to stay finite. Two individually finite
  # durations can still overflow, so the aggregation is guarded.
  defp total_duration(segments) do
    total = Enum.reduce(segments, 0.0, fn segment, sum -> sum + segment.duration end)
    if total > 0.0, do: {:ok, total}, else: {:error, :invalid_duration}
  rescue
    # Adding two finite floats raises when their sum is not finite.
    ArithmeticError -> {:error, :invalid_duration}
  end
end
