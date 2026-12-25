defmodule SoundShelf.Audio.FFmpegProgressTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Audio.FFmpegProgress

  # The decoder's public candidate bound.
  @cap 4096

  @audio_frame """
  bitrate=N/A
  total_size=N/A
  out_time_us=600000
  out_time_ms=600000
  out_time=00:00:00.600000
  dup_frames=0
  drop_frames=0
  speed=0.199x
  progress=continue
  """

  @video_frame """
  frame=1
  fps=1.00
  stream_0_1_q=-1.0
  bitrate=N/A
  total_size=231967
  out_time_us=N/A
  out_time_ms=N/A
  out_time=N/A
  dup_frames=0
  drop_frames=0
  speed=N/A
  progress=continue
  """

  @end_frame """
  bitrate=  46.2kbits/s
  total_size=3466746
  out_time_us=600000000
  out_time_ms=600000000
  out_time=00:10:00.000000
  dup_frames=0
  drop_frames=0
  speed=  43x
  progress=end
  """

  # Feeds the whole input in one chunk.
  defp decode(input) do
    {events, state} = FFmpegProgress.feed(FFmpegProgress.new(), input)
    {trailing, _state} = FFmpegProgress.flush(state)
    canonical(events ++ if(trailing == "", do: [], else: [{:ordinary, trailing}]))
  end

  # Feeds the input byte by byte: chunk boundaries must never change the
  # classification.
  defp decode_split(input) do
    {events, state} =
      input
      |> :binary.bin_to_list()
      |> Enum.reduce({[], FFmpegProgress.new()}, fn byte, {events, state} ->
        {more, state} = FFmpegProgress.feed(state, <<byte>>)
        {events ++ more, state}
      end)

    {trailing, _state} = FFmpegProgress.flush(state)
    canonical(events ++ if(trailing == "", do: [], else: [{:ordinary, trailing}]))
  end

  # Merges adjacent ordinary events across the whole sequence, so inputs
  # fed differently compare by classification rather than segmentation.
  defp canonical(events) do
    events
    |> Enum.reduce([], fn
      {:ordinary, bytes}, [{:ordinary, previous} | rest] ->
        [{:ordinary, previous <> bytes} | rest]

      event, acc ->
        [event | acc]
    end)
    |> Enum.reverse()
    |> Enum.reject(fn
      {:ordinary, ""} -> true
      _event -> false
    end)
  end

  defp ordinary_bytes(events) do
    events
    |> Enum.filter(fn
      {:ordinary, _bytes} -> true
      _frame -> false
    end)
    |> Enum.map(fn {:ordinary, bytes} -> bytes end)
    |> IO.iodata_to_binary()
  end

  defp frames(events) do
    Enum.filter(events, fn
      {:frame, _bytes, _info} -> true
      _ordinary -> false
    end)
  end

  test "a complete audio-only frame is recognized with its exact bytes" do
    events = decode(@audio_frame)

    assert [{:frame, bytes, info}] = frames(events)
    assert bytes == @audio_frame
    assert info.progress == :continue
    assert info.out_time_us == "600000"
    assert ordinary_bytes(events) == ""
  end

  test "the video-prefix form of an encode with attached art is recognized" do
    events = decode(@video_frame)

    assert [{:frame, bytes, info}] = frames(events)
    assert bytes == @video_frame
    assert info.progress == :continue
    assert info.out_time_us == "N/A"
    assert ordinary_bytes(events) == ""
  end

  test "an end frame is recognized with its kind" do
    events = decode(@end_frame)

    assert [{:frame, bytes, info}] = frames(events)
    assert bytes == @end_frame
    assert info.progress == :end
    assert info.out_time_us == "600000000"
  end

  test "byte-by-byte feeding recognizes the same frames" do
    input = @audio_frame <> "diagnostic line\n" <> @end_frame

    assert decode_split(input) == decode(input)

    events = decode_split(input)
    assert [_first, _second] = frames(events)
    assert ordinary_bytes(events) == "diagnostic line\n"
  end

  test "coalesced frames are each recognized" do
    input = @audio_frame <> @audio_frame <> @end_frame

    events = decode(input)

    assert [first, second, third] = frames(events)
    assert {:frame, @audio_frame, %{progress: :continue}} = first
    assert {:frame, @audio_frame, %{progress: :continue}} = second
    assert {:frame, @end_frame, %{progress: :end}} = third
    assert ordinary_bytes(events) == ""
  end

  test "interleaved diagnostics keep their bytes in order around the frames" do
    input =
      "before\n" <>
        @audio_frame <>
        "middle diagnostic\n" <>
        @end_frame <>
        "after\n"

    events = decode(input)

    assert [_first, _second] = frames(events)
    assert ordinary_bytes(events) == "before\nmiddle diagnostic\nafter\n"

    assert [
             {:ordinary, "before\n"},
             {:frame, @audio_frame, %{progress: :continue}},
             {:ordinary, "middle diagnostic\n"},
             {:frame, @end_frame, %{progress: :end}},
             {:ordinary, "after\n"}
           ] = events
  end

  test "diagnostic text inside a candidate invalidates it byte-for-byte" do
    [head, _rest] = String.split(@audio_frame, "out_time_us=", parts: 2)
    input = head <> "out_time_us=broken\ndiagnostic\ntail\n"

    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a wrong field order is not a report" do
    input = String.replace(@audio_frame, "total_size=N/A\n", "")
    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a malformed value shape is not a report" do
    input = String.replace(@audio_frame, "speed=0.199x", "speed=fast")
    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "an arbitrary run of key=value lines is not skipped" do
    input = "out_time_us=600000\nsome_key=1\nother=2\nprogress=continue\n"
    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a line starting with bitrate= that is not a report stays ordinary" do
    input = "bitrate=N/A\nnonsense\n"
    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a frame start after an invalid candidate is still examined" do
    input = "bitrate=N/A\n" <> @audio_frame
    events = decode(input)

    # The first bitrate line is invalidated by the second one (the sequence
    # expects total_size), but the second one starts a fresh candidate.
    assert [%{progress: :continue}] =
             events |> frames() |> Enum.map(fn {:frame, _bytes, info} -> info end)

    assert ordinary_bytes(events) == "bitrate=N/A\n"
  end

  test "an incomplete report flushes byte-for-byte" do
    [head, _rest] = String.split(@audio_frame, "drop_frames=", parts: 2)
    input = head

    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a partial line without a newline flushes byte-for-byte" do
    input = "bitrate=N/A\ntotal_size"
    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "a line split beyond the cap stays ordinary through the next newline" do
    long_value = String.duplicate("9", 5_000)
    input = "bitrate=N/A\ntotal_size=" <> long_value <> "\n" <> @end_frame

    events = decode_split(input)

    # The overlong line is never scanned for a report suffix; the frame
    # after its newline is recognized again.
    assert [_one] = frames(events)

    ordinary = ordinary_bytes(events)
    assert ordinary == "bitrate=N/A\ntotal_size=" <> long_value <> "\n"
    assert {:frame, @end_frame, %{progress: :end}} = hd(frames(events))
  end

  test "a single overlong diagnostic line does not grow the buffer" do
    input = String.duplicate("d", 10_000) <> "\n" <> @audio_frame

    events = decode_split(input)

    assert [_one] = frames(events)
    assert ordinary_bytes(events) == String.duplicate("d", 10_000) <> "\n"
  end

  test "an accumulated candidate beyond the cap flushes as ordinary output" do
    # A candidate of valid-looking lines that never terminates: each line
    # is a plausible next field only once, so pad with stream_q lines,
    # which repeat. The video prefix allows them before bitrate.
    padding = Enum.map_join(1..300, fn index -> "stream_0_#{index}_q=-1.0\n" end)
    input = "frame=1\nfps=1.00\n" <> padding

    events = decode(input)

    assert frames(events) == []

    # Every byte comes back. The recognition gives up once the candidate
    # crosses the cap, so the remainder is ordinary output in order.
    assert ordinary_bytes(events) == input
  end

  test "a complete report that crosses the cap is ordinary output" do
    # A huge but well-formed bitrate value lets one coalesced input reach
    # the cap exactly before its final line. The completing line crosses
    # the cap, so the whole report is ordinary output.
    rest = """
    total_size=N/A
    out_time_us=600000
    out_time_ms=600000
    out_time=00:00:00.600000
    dup_frames=0
    drop_frames=0
    speed=1.0x
    """

    digit_count =
      @cap - byte_size("bitrate=") - byte_size("kbits/s\n") - byte_size(rest)

    input =
      "bitrate=" <> String.duplicate("9", digit_count) <> "kbits/s\n" <> rest <> "progress=end\n"

    events = decode(input)

    assert frames(events) == []
    assert ordinary_bytes(events) == input
  end

  test "the video prefix fields are optional and ordered" do
    without_stream_q = String.replace(@video_frame, "stream_0_1_q=-1.0\n", "")
    assert [%{progress: :continue}] = decode_frames(without_stream_q)

    without_fps = String.replace(@video_frame, "fps=1.00\n", "")
    assert [%{progress: :continue}] = decode_frames(without_fps)

    # fps before frame is not part of the report: the stray line is
    # ordinary output and the report itself starts at its frame field.
    reordered = "fps=1.00\nframe=1\nstream_0_1_q=-1.0\n" <> audio_tail()
    events = decode(reordered)
    assert [%{progress: :end}] = events |> frames() |> Enum.map(fn {:frame, _b, info} -> info end)
    assert ordinary_bytes(events) == "fps=1.00\n"
  end

  test "several stream quality lines repeat" do
    input =
      "frame=1\nfps=1.00\nstream_0_0_q=-1.0\nstream_0_1_q=28.0\n" <> audio_tail()

    assert [%{progress: :end}] = decode_frames(input)
  end

  test "negative and zero positions are still recognized frames" do
    negative = String.replace(@audio_frame, "out_time_us=600000", "out_time_us=-12")
    assert [%{out_time_us: "-12"}] = decode_frames(negative)

    zero = String.replace(@audio_frame, "out_time_us=600000", "out_time_us=0")
    assert [%{out_time_us: "0"}] = decode_frames(zero)
  end

  test "padded speed and bitrate values are recognized" do
    assert [%{progress: :end}] = decode_frames(@end_frame)
  end

  defp decode_frames(input) do
    input |> decode() |> frames() |> Enum.map(fn {:frame, _bytes, info} -> info end)
  end

  defp audio_tail do
    """
    bitrate=N/A
    total_size=N/A
    out_time_us=600000
    out_time_ms=600000
    out_time=00:00:00.600000
    dup_frames=0
    drop_frames=0
    speed=1.0x
    progress=end
    """
  end
end
