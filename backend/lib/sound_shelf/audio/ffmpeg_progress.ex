defmodule SoundShelf.Audio.FFmpegProgress do
  @moduledoc """
  Incremental, bounded decoding of FFmpeg `-progress` reports on a byte
  stream.

  FFmpeg writes newline-delimited key/value reports to the progress pipe.
  Each report is a fixed sequence of fields ending in `progress=continue`
  or `progress=end`. The audio-only form is `bitrate`, `total_size`,
  `out_time_us`, `out_time_ms`, `out_time`, `dup_frames`, `drop_frames`,
  `speed` and `progress`; an encode with attached art prepends the video
  fields `frame`, `fps` and `stream_<output>_<stream>_q`. The forms were
  confirmed against the pinned FFmpeg 8 binary.

  The chunks of a captured stream are aligned neither to lines nor to
  reports, so the decoder buffers a candidate report across chunks. The
  candidate buffer is bounded to 4 KiB including a partial line. A line
  split beyond the cap stays ordinary output through the next newline
  instead of being scanned for an apparent report suffix.

  Recognition is strict: the exact field sequence and the value shapes of
  the two known forms. Anything else — an incomplete report, an unknown
  field order, interleaved diagnostic text — is not a report at all, and
  every byte of it goes back as ordinary output in its original order.
  Only complete recognized reports are ever taken out of the stream;
  nothing is invented and nothing else is dropped.
  """

  # The candidate buffer cap, including a partial line.
  @cap 4096

  # The value shapes of the report fields, confirmed against the pinned
  # binary: measurements and decodes print `N/A` for bitrate and size,
  # encodes print them with leading padding, and `out_time_us` is `N/A`
  # for the whole pass when an attached picture is copied.
  @shapes %{
    frame: ~r/^\d+$/,
    fps: ~r/^\d+(\.\d+)?$/,
    stream_q: ~r/^-?\d+(\.\d+)?$/,
    bitrate: ~r/^(N\/A|\s*\d+(\.\d+)?kbits\/s)$/,
    total_size: ~r/^(N\/A|-?\d+)$/,
    out_time_us: ~r/^(N\/A|-?\d+)$/,
    out_time_ms: ~r/^(N\/A|-?\d+)$/,
    out_time: ~r/^(N\/A|-?\d+:\d{2}:\d{2}(\.\d+)?)$/,
    dup_frames: ~r/^\d+$/,
    drop_frames: ~r/^\d+$/,
    speed: ~r/^(N\/A|\s*\d+(\.\d+)?x)$/,
    progress: ~r/^(continue|end)$/
  }

  @keys %{
    "frame" => :frame,
    "fps" => :fps,
    "bitrate" => :bitrate,
    "total_size" => :total_size,
    "out_time_us" => :out_time_us,
    "out_time_ms" => :out_time_ms,
    "out_time" => :out_time,
    "dup_frames" => :dup_frames,
    "drop_frames" => :drop_frames,
    "speed" => :speed,
    "progress" => :progress
  }

  # The acceptable next field at each point of a report. The video prefix
  # fields are individually optional but ordered; `stream_q` may repeat
  # when several output streams report a quality.
  @accept %{
    start: [:frame, :bitrate],
    frame: [:fps, :stream_q, :bitrate],
    fps: [:stream_q, :bitrate],
    stream_q: [:stream_q, :bitrate],
    bitrate: [:total_size],
    total_size: [:out_time_us],
    out_time_us: [:out_time_ms],
    out_time_ms: [:out_time],
    out_time: [:dup_frames],
    dup_frames: [:drop_frames],
    drop_frames: [:speed],
    speed: [:progress]
  }

  @doc """
  Creates the empty decoder state.
  """
  def new do
    %{line: "", candidate: "", expect: nil, out_time_us: nil, swallowing: false}
  end

  @doc """
  Feeds one chunk of bytes and returns `{events, state}`.

  An event is `{:ordinary, bytes}` — bytes that are certainly not part of
  a report — or `{:frame, bytes, info}` — one complete recognized report
  with its exact bytes. `info` carries the report kind (`:continue` or
  `:end`) and the raw `out_time_us` value, which is `N/A` or an integer
  string. Events are in the original byte order, and adjacent ordinary
  events are merged: the classification of a byte never depends on where
  a chunk boundary fell.
  """
  def feed(state, bytes) when is_binary(bytes) do
    consume(%{state | line: state.line <> bytes}, [])
  end

  @doc """
  Flushes the decoder at the end of the stream.

  Incomplete reports and partial lines are ordinary output: the pending
  bytes come back byte-for-byte, in order.
  """
  def flush(state) do
    {state.candidate <> state.line, new()}
  end

  # Pulls one newline-terminated line at a time out of the line buffer.
  defp consume(%{swallowing: true} = state, events), do: swallow(state, events)

  defp consume(state, events) do
    case split_line(state.line) do
      {:line, line, rest} ->
        complete_line(line, %{state | line: rest}, events)

      :partial ->
        scan_partial(state, events)
    end
  end

  # A partial line at the end of the available bytes. Once the candidate
  # and the partial line together cross the cap, all of it is ordinary
  # output in order, and the rest of this line is swallowed rather than
  # scanned for an apparent report suffix.
  defp scan_partial(state, events) do
    if over_cap?(state) do
      finish(
        %{
          state
          | candidate: "",
            expect: nil,
            out_time_us: nil,
            line: "",
            swallowing: true
        },
        events,
        state.candidate <> state.line
      )
    else
      finish(state, events, "")
    end
  end

  # Inside an over-cap line: every byte through the next newline is
  # ordinary output and is never scanned for a report suffix. The bytes
  # leave eagerly because they can never join a report.
  defp swallow(state, events) do
    case split_line(state.line) do
      {:line, line, rest} ->
        consume(%{state | line: rest, swallowing: false}, ordinary(events, line))

      :partial ->
        finish(%{state | line: ""}, events, state.line)
    end
  end

  # One complete line, either while scanning or inside a candidate.
  defp complete_line(line, %{expect: nil} = state, events) do
    case start_accept(line) do
      {:ok, expect} ->
        consume(%{state | candidate: line, expect: expect, out_time_us: nil}, events)

      :error ->
        consume(state, ordinary(events, line))
    end
  end

  defp complete_line(line, state, events) do
    case accept_line(state.expect, line) do
      {:frame, kind} ->
        bytes = state.candidate <> line
        info = %{progress: kind, out_time_us: state.out_time_us}
        state = %{state | candidate: "", expect: nil, out_time_us: nil}

        if byte_size(bytes) > @cap do
          consume(state, ordinary(events, bytes))
        else
          consume(state, [{:frame, bytes, info} | events])
        end

      {:candidate, expect, out_time_us} ->
        state = %{
          state
          | candidate: state.candidate <> line,
            expect: expect,
            out_time_us: out_time_us || state.out_time_us
        }

        if byte_size(state.candidate) > @cap do
          # An overgrown candidate is not a report: every byte goes back
          # in order and scanning starts over. The remainder of the line
          # buffer is unaffected.
          consume(
            %{state | candidate: "", expect: nil, out_time_us: nil},
            ordinary(events, state.candidate)
          )
        else
          consume(state, events)
        end

      :ordinary ->
        # The candidate was never a report. Its bytes go back in order
        # before this line, and the line itself is examined afresh: it
        # may start a report of its own.
        events = ordinary(events, state.candidate)
        complete_line(line, %{state | candidate: "", expect: nil, out_time_us: nil}, events)
    end
  end

  # The first line of a candidate. Audio-only reports start at `bitrate`;
  # reports of an encode with attached art start at `frame`.
  defp start_accept(line) do
    with {:ok, field, value} <- field(line),
         true <- field in @accept.start,
         :ok <- shape(field, value) do
      {:ok, field}
    else
      _no_start -> :error
    end
  end

  # The next field of a candidate report: the exact field the sequence
  # allows here, with a value of its shape. The `progress` line completes
  # the report.
  defp accept_line(expect, line) do
    with {:ok, field, value} <- field(line),
         true <- field in @accept[expect],
         :ok <- shape(field, value) do
      if field == :progress do
        {:frame, progress_kind(value)}
      else
        {:candidate, field, capture(field, value)}
      end
    else
      _no_match -> :ordinary
    end
  end

  # The progress value: the shape admits exactly these two, so the mapping
  # is exhaustive and no atom is ever created from input.
  defp progress_kind("continue"), do: :continue
  defp progress_kind("end"), do: :end

  # Only the position field is captured for the report info.
  defp capture(:out_time_us, value), do: value
  defp capture(_field, _value), do: nil

  # A line is `key=value` with its newline. Keys are the fixed report
  # fields; the video quality key carries output and stream numbers.
  defp field(line) do
    case :binary.split(line, "=") do
      [key, value] -> named_field(key, String.trim_trailing(value, "\n"))
      [_no_value] -> :error
    end
  end

  defp named_field(key, value) do
    case Map.fetch(@keys, key) do
      {:ok, field} -> {:ok, field, value}
      :error -> stream_field(key, value)
    end
  end

  defp stream_field(key, value) do
    if Regex.match?(~r/^stream_\d+_\d+_q$/, key) do
      {:ok, :stream_q, value}
    else
      :error
    end
  end

  defp shape(field, value) do
    if Regex.match?(@shapes[field], value), do: :ok, else: :error
  end

  defp over_cap?(state), do: byte_size(state.candidate) + byte_size(state.line) > @cap

  defp split_line(data) do
    case :binary.split(data, "\n") do
      [before_newline, rest] -> {:line, before_newline <> "\n", rest}
      [_partial] -> :partial
    end
  end

  defp ordinary(events, ""), do: events
  defp ordinary(events, bytes), do: [{:ordinary, bytes} | events]

  # Events accumulate in reverse and finish in byte order, with trailing
  # ordinary bytes appended when there are any.
  defp finish(state, events, ""), do: {finish_events(events), state}

  defp finish(state, events, trailing) do
    {finish_events([{:ordinary, trailing} | events]), state}
  end

  defp finish_events(events) do
    events
    |> Enum.reverse()
    |> merge_ordinary([])
  end

  # Adjacent ordinary events merge into one: the classification of a byte
  # never depends on where a chunk boundary fell, so the output does not
  # either.
  defp merge_ordinary([], acc), do: Enum.reverse(acc)

  defp merge_ordinary([{:ordinary, a}, {:ordinary, b} | rest], acc) do
    merge_ordinary([{:ordinary, a <> b} | rest], acc)
  end

  defp merge_ordinary([event | rest], acc), do: merge_ordinary(rest, [event | acc])
end
