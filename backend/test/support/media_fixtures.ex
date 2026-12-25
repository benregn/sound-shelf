defmodule SoundShelf.MediaFixtures do
  @moduledoc """
  Generates real audio and artwork fixtures for media preparation tests.

  Fixtures exercise codec, metadata, loudness and validation behavior using
  synthetic inputs rather than operator media.
  """

  @doc "A real mono MP3 with a varying level, long enough to measure loudness."
  def mono_mp3(root, name \\ "mono.mp3") do
    generate_mp3(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=44100",
      ["-b:a", "128k"]
    )
  end

  @doc "A real stereo MP3 with a varying level, long enough to measure loudness."
  def stereo_mp3(root, name \\ "stereo.mp3") do
    generate_mp3(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4))|0.1*sin(660*2*PI*t)*(0.6+0.4*sin(2*PI*t/5)):c=stereo:d=12:s=44100",
      ["-q:a", "2"]
    )
  end

  @doc """
  A real mono AAC/M4A with a varying level, long enough to measure loudness.

  The source carries its own title and artist so a preparation has to prove
  that the entered values win.
  """
  def mono_m4a(root, name \\ "mono.m4a") do
    generate_m4a(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=44100"
    )
  end

  @doc """
  A generated high-crest AAC/M4A whose normalized single-encode candidate
  exercises AAC true-peak overshoot.
  """
  def high_crest_m4a(root, name \\ "high-crest.m4a") do
    generate_tagged_m4a(
      root,
      name,
      "aevalsrc=0.12*sin(2*PI*220*t)+if(lt(mod(t\\,2)\\,0.02)\\,0.55*sin(2*PI*3000*t)\\,0):d=12:s=44100",
      "Source Title",
      "Source Artist",
      44_100,
      1,
      []
    )
  end

  @doc """
  A generated peak-constrained mono AAC/M4A whose dynamic normalization
  undershoots the loudness target without offset calibration.
  """
  def dynamic_undershoot_m4a(root, name \\ "dynamic-undershoot.m4a") do
    generate_tagged_m4a(
      root,
      name,
      "anoisesrc=d=12:r=22050:a=0.02:seed=42",
      "Source Title",
      "Source Artist",
      22_050,
      1,
      ["-af", "volume='if(lt(mod(t,4),0.5),8,1)':eval=frame,lowpass=f=3000"]
    )
  end

  @doc """
  A real stereo AAC/M4A with a varying level, long enough to measure loudness.

  The source carries its own title and artist so a preparation has to prove
  that the entered values win.
  """
  def stereo_m4a(root, name \\ "stereo.m4a") do
    generate_m4a(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4))|0.1*sin(660*2*PI*t)*(0.6+0.4*sin(2*PI*t/5)):c=stereo:d=12:s=48000"
    )
  end

  @doc """
  A real mono AAC/M4A at a low supported rate, long enough to measure
  loudness. The native encoder reduces the requested bitrate at this rate
  without changing the rate or layout.
  """
  def low_rate_m4a(root, name \\ "low-rate.m4a") do
    generate_m4a(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=8000"
    )
  end

  @doc "A real MP3 whose loudness range is wider than the linear normalization target."
  def varied_mp3(root, name \\ "varied.mp3") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=0.05*sin(440*2*PI*t):d=12:s=44100",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=0.5*sin(440*2*PI*t):d=12:s=44100",
          "-filter_complex",
          "[0:a][1:a]concat=n=2:v=0:a=1",
          "-c:a",
          "libmp3lame",
          "-q:a",
          "2",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real mono MP3 whose tone carries two planted quiet gaps.

  The gaps run 3.0–6.2 and 8.5–11.3 seconds, so a silence scan reports
  candidate chapter starts at their ends, 6.2 and 11.3 seconds, give or
  take the encoding's frame quantization.
  """
  def gapped_mp3(root, name \\ "gapped.mp3") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=frequency=440:sample_rate=44100:duration=20",
          "-af",
          "volume=0:enable='between(t,3,6.2)+between(t,8.5,11.3)'",
          "-c:a",
          "libmp3lame",
          "-b:a",
          "128k",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real mono MP3 whose one quiet gap ends almost exactly at the end of
  the file.

  The gap runs 17.0–19.97 seconds of a twenty-second file, so its end is
  inside the margin of audio a scan requires after a gap end. A scan of
  this file reports no suggestion.
  """
  def trailing_gap_mp3(root, name \\ "trailing-gap.mp3") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=frequency=440:sample_rate=44100:duration=20",
          "-af",
          "volume=0:enable='between(t,17,19.97)'",
          "-c:a",
          "libmp3lame",
          "-b:a",
          "128k",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real AAC/M4A whose one quiet gap ends exactly on a whole second.

  The silence runs 1.0–4.00006 seconds of a six-second file, which the
  silence detector reports as `silence_end: 4` — an integer, without the
  decimal point the detector prints for fractional ends. Real audio
  follows the end, so a scan of this file reports exactly one suggestion,
  at four seconds. The encoding options are part of the recipe — even a
  bitrate flag shifts the frame quantization and the end is no longer
  printed as a bare integer.
  """
  def whole_second_gap_m4a(root, name \\ "whole-second-gap.m4a") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=if(between(t\\,1\\,4.00006)\\,0\\,0.3):s=48000:d=6",
          "-c:a",
          "aac",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc "A real MP3 without any audible signal."
  def silent_mp3(root, name \\ "silent.mp3") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "anullsrc=r=44100:cl=mono",
          "-t",
          "6",
          "-c:a",
          "libmp3lame",
          "-q:a",
          "2",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc "A real mono AAC/M4A without any audible signal."
  def silent_m4a(root, name \\ "silent.m4a") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "anullsrc=r=44100:cl=mono",
          "-t",
          "6",
          "-c:a",
          "aac",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real, decodable MP3 that is shorter than the staged source.

  It carries the same title and artist and is normalized to the same target,
  so only its duration tells it apart from a complete candidate.
  """
  def shortened_mp3(
        root,
        name \\ "shortened.mp3",
        title \\ "The Long Book",
        author \\ "A. Writer"
      ) do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=7:s=44100",
          "-af",
          "loudnorm=I=-16.0:TP=-2.0",
          "-ar",
          "44100",
          "-ac",
          "1",
          "-c:a",
          "libmp3lame",
          "-q:a",
          "2",
          "-metadata",
          "title=#{title}",
          "-metadata",
          "artist=#{author}",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real, decodable AAC/M4A that is shorter than the staged source.

  It carries the same title and artist and is normalized to the same target,
  so only its duration tells it apart from a complete candidate.
  """
  def shortened_m4a(
        root,
        name \\ "shortened.m4a",
        title \\ "The Long Book",
        author \\ "A. Writer"
      ) do
    generate_tagged_m4a(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=7:s=44100",
      title,
      author,
      44_100,
      1,
      ["-af", "loudnorm=I=-16.0:TP=-2.0"]
    )
  end

  @doc """
  A real, decodable and normalized MP3 that carries the given title and
  author and matches the source duration.
  """
  def normalized_mp3(
        root,
        name \\ "normalized.mp3",
        title \\ "The Long Book",
        author \\ "A. Writer"
      ) do
    generate_tagged_mp3(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t):d=12:s=44100",
      title,
      author,
      ["-af", "loudnorm=I=-16.0:TP=-2.0"]
    )
  end

  @doc """
  A real, decodable and normalized AAC/M4A that carries the given title and
  author at the given sample rate and channel count and matches the source
  duration.
  """
  def normalized_m4a(
        root,
        name \\ "normalized.m4a",
        title \\ "The Long Book",
        author \\ "A. Writer",
        sample_rate \\ 44_100,
        channels \\ 1
      ) do
    exprs =
      if channels == 2,
        do: "0.15*sin(440*2*PI*t)|0.1*sin(660*2*PI*t):c=stereo",
        else: "0.15*sin(440*2*PI*t)"

    generate_tagged_m4a(
      root,
      name,
      "aevalsrc=exprs=#{exprs}:d=12:s=#{sample_rate}",
      title,
      author,
      sample_rate,
      channels,
      ["-af", "loudnorm=I=-16.0:TP=-2.0"]
    )
  end

  @doc """
  A real, decodable MP3 that carries the entered title and author but keeps
  the source level instead of the normalized one.
  """
  def unnormalized_mp3(
        root,
        name \\ "unnormalized.mp3",
        title \\ "The Long Book",
        author \\ "A. Writer"
      ) do
    generate_tagged_mp3(
      root,
      name,
      "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=44100",
      title,
      author
    )
  end

  @doc """
  A real, decodable MP3 that carries the entered title and artist and reaches
  the normalized loudness, but whose true peak is above the approved limit.
  """
  def peaky_mp3(
        root,
        name \\ "peaky.mp3",
        title \\ "The Long Book",
        author \\ "A. Writer"
      ) do
    generate_tagged_mp3(
      root,
      name,
      "aevalsrc=exprs=0.25*sin(440*2*PI*t)+if(lt(mod(t\\,1)\\,0.002)\\,0.9\\,0):d=12:s=44100",
      title,
      author
    )
  end

  @doc """
  A real MPEG-TS recording split into ordered HLS-like segments.

  `codec` is `:mp3` or `:aac`. Every segment is a real MPEG-TS file with its
  own timestamps, and its measured duration is returned with it, so a
  generated playlist can declare plausible durations.

  Every segment is returned as a map with its `:reference`, its `:body` and
  its `:duration`.
  """
  def mpegts_segments(root, name, codec, segment_seconds) do
    pattern = Path.join(root, "#{name}_%03d.ts")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=0.15*sin(440*2*PI*t):d=12:s=44100",
          "-c:a",
          mpegts_encoder(codec),
          "-b:a",
          "128k",
          "-f",
          "segment",
          "-segment_time",
          Integer.to_string(segment_seconds),
          "-segment_format",
          "mpegts",
          pattern
        ],
        stderr_to_stdout: true
      )

    root
    |> Path.join("#{name}_*.ts")
    |> Path.wildcard()
    |> Enum.sort()
    |> Enum.map(&mpegts_segment(&1))
  end

  @doc """
  Encrypts bytes with AES-128 in CBC mode.

  The padding is PKCS#7 unless `:none` is given, which keeps the bytes as
  they are, so a test can build a segment with a malformed padding.
  """
  def aes_128_cbc(bytes, key, iv, opts \\ []) do
    padding = Keyword.get(opts, :padding, :pkcs_padding)
    :crypto.crypto_one_time(:aes_128_cbc, key, iv, bytes, padding: padding)
  end

  @doc """
  A completed version 3 media playlist body for the given segments.

  `encryption` is either `nil` or `{reference, key, iv}` for one identity
  AES-128 key with an explicit IV. The key itself is never part of the
  playlist.
  """
  def media_playlist(segments, encryption \\ nil) do
    header = ["#EXTM3U", "#EXT-X-VERSION:3"]

    body =
      Enum.flat_map(segments, fn segment ->
        ["#EXTINF:#{segment.duration},", segment.reference]
      end)

    Enum.join(header ++ key_lines(encryption) ++ body ++ ["#EXT-X-ENDLIST"], "\n") <> "\n"
  end

  defp key_lines(nil), do: []

  defp key_lines({reference, _key, iv}) do
    [~s(#EXT-X-KEY:METHOD=AES-128,URI="#{reference}",IV=0x#{Base.encode16(iv, case: :lower)})]
  end

  defp mpegts_encoder(:mp3), do: "libmp3lame"
  defp mpegts_encoder(:aac), do: "aac"
  defp mpegts_encoder(:ac3), do: "ac3"

  defp mpegts_segment(path) do
    %{reference: Path.basename(path), body: File.read!(path), duration: mpegts_duration(path)}
  end

  defp mpegts_duration(path) do
    {output, 0} =
      System.cmd(
        "ffprobe",
        [
          "-hide_banner",
          "-v",
          "error",
          "-protocol_whitelist",
          "file",
          "-f",
          "mpegts",
          "-show_entries",
          "format=duration",
          "-of",
          "csv=p=0",
          path
        ],
        stderr_to_stdout: true
      )

    {duration, ""} = output |> String.trim() |> Float.parse()
    duration
  end

  @doc """
  A real MPEG-TS recording with two audio streams, one MP3 and one AC3.

  The supported payload shape is exactly one audio stream, so this recording
  has to be refused instead of being reduced to its first stream.
  """
  def mpegts_two_audio_streams(root, name \\ "two-audio.ts") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=3:sample_rate=44100",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=3:sample_rate=44100",
          "-map",
          "0:a",
          "-map",
          "1:a",
          "-c:a:0",
          "libmp3lame",
          "-c:a:1",
          "ac3",
          "-f",
          "mpegts",
          path
        ],
        stderr_to_stdout: true
      )

    %{reference: Path.basename(path), body: File.read!(path), duration: mpegts_duration(path)}
  end

  def audio(root, extension, codec) do
    path = Path.join(root, "tone.#{extension}")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=0.3",
          "-c:a",
          codec,
          "-metadata",
          "title=Test tone",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A long MP3 made by stream-copying the short fixture rather than encoding
  an hour of audio. Its duration is real container evidence, but the fixture
  builds in a fraction of a second even under a parallel test suite.
  """
  def looped_mp3(root, seconds \\ 3_602, name \\ "looped.mp3") do
    source = audio(root, "mp3", "libmp3lame")
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-stream_loop",
          "-1",
          "-i",
          source,
          "-t",
          to_string(seconds),
          "-c",
          "copy",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A six-second mono tone whose pitch changes from 440 Hz to 880 Hz at three
  seconds, for verifying that an extracted interval starts at the requested
  boundary rather than merely having the right duration.
  """
  def boundary_tone(root, extension, codec) do
    path = Path.join(root, "boundary-tone.#{extension}")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "aevalsrc=exprs=0.2*sin(if(lt(t\\,3)\\,440\\,880)*2*PI*t):d=6:s=44100",
          "-c:a",
          codec,
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  def wav_wrapped_mp3(root) do
    path = Path.join(root, "wrapped.mp3")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=1",
          "-c:a",
          "libmp3lame",
          "-f",
          "wav",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real JPEG picture with a payload of its own.

  It differs from the decorated fixture's picture in color and size, so a
  control can replace one attached picture with another picture of the same
  codec and a different payload.
  """
  def replacement_jpeg(root, name \\ "replacement.jpg") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "color=c=orange:s=48x48:d=0.04",
          "-frames:v",
          "1",
          "-c:v",
          "mjpeg",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real PNG picture with a payload of its own.

  It differs from the decorated fixture's picture in color and size, so a
  control can replace one attached picture with another picture of the same
  codec and a different payload.
  """
  def replacement_png(root, name \\ "replacement.png") do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "color=c=purple:s=40x40:d=0.04",
          "-frames:v",
          "1",
          "-c:v",
          "png",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  @doc """
  A real file with metadata, one chapter and an attached picture.

  By default the audio is a short tone that the frame limit truncates, so it
  cannot be measured. With `measurable: true` the audio is a varying-level
  signal that is long enough to measure loudness, so the file can also be
  used as a preparation source. The measurable variant gets its own file
  name, so both variants can exist in one directory.

  With `chapters: :multiple` the file carries three ordered chapters
  instead of one, so a chapter count and order have something to compare.
  The default keeps its single chapter.

  With `rate:` the measurable audio uses that sample rate, so a low rate
  can be exercised. The default keeps its 44,100 Hz.

  With `image: :png` the attached picture is encoded as a PNG instead of a
  JPEG. With `image: :gif` it is encoded as a GIF, so a source with an
  unsupported attached picture can be generated; the GIF picture only fits
  the MP3 container. The default keeps its JPEG picture.

  With `duration:` the measurable audio runs that many seconds instead of
  the default twelve, so a test that does not need full-length audio pays
  less for generation, measurement and encoding. The chapter times stay
  fixed, so a shorter duration only fits the single-chapter variant.
  """
  def decorated(root, extension, codec, opts \\ []) do
    measurable = Keyword.get(opts, :measurable, false)
    chapters = Keyword.get(opts, :chapters, :single)
    rate = Keyword.get(opts, :rate, 44_100)
    image = Keyword.get(opts, :image, :jpeg)
    duration = Keyword.get(opts, :duration, 12)
    name = decorated_name(measurable, chapters, rate, image, duration)
    metadata = Path.join(root, "chapters-#{name}-#{extension}.txt")

    File.write!(metadata, decorated_metadata(chapters, measurable))

    path = Path.join(root, "#{name}.#{extension}")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        # A frame limit truncates the audio, so only the short variant
        # uses it.
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          decorated_audio(measurable, rate, duration),
          "-f",
          "lavfi",
          "-i",
          "color=c=blue:s=32x32:d=0.04",
          "-f",
          "ffmetadata",
          "-i",
          metadata,
          "-map",
          "0:a",
          "-map",
          "1:v",
          "-map_metadata",
          "2",
          "-map_chapters",
          "2",
          "-c:a",
          codec,
          "-c:v",
          image_codec(image),
          "-disposition:v",
          "attached_pic"
        ] ++
          if(measurable, do: [], else: ["-frames:v", "1"]) ++ [path],
        stderr_to_stdout: true
      )

    path
  end

  # Each variant keeps its own file name, so several decorated fixtures can
  # exist in one directory.
  defp decorated_name(measurable, chapters, rate, image, duration) do
    [base(chapters, measurable), duration_suffix(duration), suffix(rate), image_suffix(image)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("-")
  end

  defp base(:single, true), do: "decorated-measurable"
  defp base(:single, false), do: "decorated"
  defp base(:multiple, true), do: "decorated-chapters-measurable"
  defp base(:multiple, false), do: "decorated-chapters"

  defp duration_suffix(12), do: ""
  defp duration_suffix(duration), do: "#{duration}s"

  defp suffix(44_100), do: ""
  defp suffix(rate), do: "#{rate}"

  defp image_suffix(:jpeg), do: ""
  defp image_suffix(:png), do: "png"
  defp image_suffix(:gif), do: "gif"

  defp image_codec(:jpeg), do: "mjpeg"
  defp image_codec(:png), do: "png"
  defp image_codec(:gif), do: "gif"

  # The default keeps its single short chapter. The multiple variant gives
  # the chapter count and order something to compare, and its intervals fit
  # the audio of its own variant.
  defp decorated_metadata(:single, _measurable) do
    """
    ;FFMETADATA1
    title=Tagged tone
    comment=RIFFdataWAVE
    album=Series One
    genre=Science Fiction
    date=2024-05-06
    composer=A. Composer
    [CHAPTER]
    TIMEBASE=1/1000
    START=0
    END=1000
    title=Opening
    """
  end

  defp decorated_metadata(:multiple, measurable) do
    {second, third, last} = if measurable, do: {4_000, 8_000, 12_000}, else: {400, 800, 1_000}

    """
    ;FFMETADATA1
    title=Tagged tone
    comment=RIFFdataWAVE
    album=Series One
    genre=Science Fiction
    date=2024-05-06
    composer=A. Composer
    [CHAPTER]
    TIMEBASE=1/1000
    START=0
    END=#{second}
    title=Opening
    [CHAPTER]
    TIMEBASE=1/1000
    START=#{second}
    END=#{third}
    title=Middle
    [CHAPTER]
    TIMEBASE=1/1000
    START=#{third}
    END=#{last}
    title=Closing
    """
  end

  # The measurable audio is the same varying-level signal the plain audio
  # fixtures use, so its loudness can be measured.
  defp decorated_audio(true, rate, duration) do
    "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=#{duration}:s=#{rate}"
  end

  defp decorated_audio(false, _rate, _duration), do: "sine=duration=1"

  # Replace the self-contained MOV data reference with a real QuickTime alias.
  # moov is after mdat, so increasing its size doesn't invalidate sample offsets.
  def external_reference(source, destination, target) do
    path = target <> <<0>>
    padded = if rem(byte_size(path), 2) == 1, do: path <> <<0>>, else: path

    alias_data =
      <<0::32, 0::80, 0::224, 0::96, 0::512, 0::128, 0::16, 0::16, 0::128>> <>
        <<2::16, byte_size(path)::16>> <> padded <> <<65_535::16, 0::16>>

    dref = atom_box("dref", <<0::32, 1::32>> <> atom_box("alis", alias_data))
    File.write!(destination, rewrite(File.read!(source), dref))
    destination
  end

  defp generate_tagged_mp3(root, name, source, title, author, extra \\ []) do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          source
        ] ++
          extra ++
          [
            "-ar",
            "44100",
            "-ac",
            "1",
            "-c:a",
            "libmp3lame",
            "-q:a",
            "2",
            "-metadata",
            "title=#{title}",
            "-metadata",
            "artist=#{author}",
            path
          ],
        stderr_to_stdout: true
      )

    path
  end

  defp generate_tagged_m4a(root, name, source, title, author, sample_rate, channels, extra) do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          source
        ] ++
          extra ++
          [
            "-ar",
            Integer.to_string(sample_rate),
            "-ac",
            Integer.to_string(channels),
            "-c:a",
            "aac",
            "-b:a",
            "64k",
            "-metadata",
            "title=#{title}",
            "-metadata",
            "artist=#{author}",
            path
          ],
        stderr_to_stdout: true
      )

    path
  end

  defp generate_m4a(root, name, source) do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          source,
          "-c:a",
          "aac",
          "-b:a",
          "128k",
          "-metadata",
          "title=Source Title",
          "-metadata",
          "artist=Source Artist",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

  defp generate_mp3(root, name, source, encoder_options) do
    path = Path.join(root, name)

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error", "-f", "lavfi", "-i", source, "-c:a", "libmp3lame"] ++
          encoder_options ++ [path],
        stderr_to_stdout: true
      )

    path
  end

  defp rewrite(<<>>, _dref), do: <<>>

  defp rewrite(<<size::32, type::binary-size(4), rest::binary>>, dref) do
    <<body::binary-size(^size - 8), tail::binary>> = rest

    replacement =
      cond do
        type == "dref" -> dref
        type in ["moov", "trak", "mdia", "minf", "dinf"] -> atom_box(type, rewrite(body, dref))
        true -> atom_box(type, body)
      end

    replacement <> rewrite(tail, dref)
  end

  defp atom_box(type, data), do: <<byte_size(data) + 8::32>> <> type <> data
end
