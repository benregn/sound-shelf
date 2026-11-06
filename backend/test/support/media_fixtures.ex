defmodule SoundShelf.MediaFixtures do
  alias SoundShelf.FixtureCatalogue

  @doc "A real mono MP3 with a varying level, long enough to measure loudness."
  def mono_mp3(root, name \\ "mono.mp3") do
    produce(root, name, mono_mp3_recipe(name))
  end

  @doc false
  # The complete resolved description of the mono_mp3 input: the FFmpeg
  # invocation minus the output path, including every output-affecting value.
  # The container is inferred from the output suffix, so the caller's
  # extension stays part of the recipe while its root and basename do not.
  def mono_mp3_recipe(name) do
    %{
      family: :mono_mp3,
      input: "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=44100",
      args: ["-c:a", "libmp3lame", "-b:a", "128k"],
      extension: extension_of(name),
      chapters: :none,
      artwork: :none
    }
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
    produce(root, name, mono_m4a_recipe(name))
  end

  @doc false
  # The complete resolved description of the mono_m4a input. The source
  # carries its own title and artist, so the metadata arguments are part of
  # the recipe identity.
  def mono_m4a_recipe(name) do
    %{
      family: :mono_m4a,
      input: "aevalsrc=exprs=0.15*sin(440*2*PI*t)*(0.6+0.4*sin(2*PI*t/4)):d=12:s=44100",
      args: [
        "-c:a",
        "aac",
        "-b:a",
        "128k",
        "-metadata",
        "title=Source Title",
        "-metadata",
        "artist=Source Artist"
      ],
      extension: extension_of(name),
      chapters: :none,
      artwork: :none
    }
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
    produce(root, "tone.#{extension}", audio_recipe(extension, codec))
  end

  @doc false
  # The complete resolved description of the short tone input: a 0.3-second
  # sine in the caller's codec and container with its `Test tone` tag.
  def audio_recipe(extension, codec) do
    %{
      family: :audio,
      input: "sine=duration=0.3",
      args: ["-c:a", codec, "-metadata", "title=Test tone"],
      extension: extension,
      chapters: :none,
      artwork: :none
    }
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

  # Produces a recipe input for a caller. The first request for a recipe
  # generates its bytes once through the suite's fixture catalogue; every
  # later request for the same resolved recipe reuses those immutable bytes.
  # Each caller still gets its own private writable file at the requested
  # path — never a link, a shared path or someone else's copy.
  #
  # Destination policy, deliberately defined once here:
  #
  # - Any existing object — regular file, directory, symlink — is kept
  #   untouched and its path returned, the way FFmpeg's own refusal left it.
  #   This deliberately covers dangling symlinks too: the old helper let
  #   FFmpeg write through one, creating the target outside the caller's
  #   root; refusing to write through is the intentional safety departure.
  # - Existence is decided before recipe validity, so an existing object is
  #   returned even for a name FFmpeg could not encode — FFmpeg's refusal
  #   never wrote in that case either. An absent destination still drives a
  #   real generation, so an unsupported extension or codec fails loudly.
  # - Other stat failures (permission, ENOTDIR, ...) raise instead of
  #   pretending a fixture exists.
  # - Parent directories are never created.
  defp produce(root, name, recipe) do
    path = Path.join(root, name)
    FixtureCatalogue.receipt(%{event: "request", cache: "catalogue", recipe: recipe})

    case File.lstat(path) do
      {:ok, _stat} ->
        FixtureCatalogue.receipt(%{event: "copy", result: "exists", recipe: recipe})
        path

      {:error, :enoent} ->
        write_copy(path, FixtureCatalogue.fetch!(recipe), recipe)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "inspect fixture destination", path: path
    end
  end

  # Writes the recipe's bytes to a newly created regular file the caller
  # owns: private before the payload is written, and owner-writable. The
  # exclusive create maps a concurrently appearing destination onto the same
  # keep/return path as an earlier existing one — nothing is ever
  # overwritten. If creation fails after our file was made, only that
  # proven-owned file is removed before re-raising.
  defp write_copy(path, bytes, recipe) do
    started = System.monotonic_time()

    case File.open(path, [:write, :exclusive]) do
      {:ok, io} ->
        try do
          File.chmod!(path, 0o600)
          :ok = IO.binwrite(io, bytes)
          File.close(io)
        rescue
          error ->
            File.close(io)
            File.rm(path)

            FixtureCatalogue.receipt(%{
              event: "copy",
              result: "error",
              recipe: recipe,
              elapsed_us: elapsed_us(started),
              error: Exception.message(error)
            })

            reraise error, __STACKTRACE__
        else
          _closed ->
            FixtureCatalogue.receipt(%{
              event: "copy",
              result: "ok",
              recipe: recipe,
              elapsed_us: elapsed_us(started),
              bytes: byte_size(bytes)
            })
        end

        path

      {:error, :eexist} ->
        FixtureCatalogue.receipt(%{event: "copy", result: "exists", recipe: recipe})
        path

      {:error, reason} ->
        error =
          File.Error.exception(reason: reason, action: "create fixture copy", path: path)

        FixtureCatalogue.receipt(%{
          event: "copy",
          result: "error",
          recipe: recipe,
          elapsed_us: elapsed_us(started),
          error: Exception.message(error)
        })

        raise error
    end
  end

  defp elapsed_us(started) do
    System.convert_time_unit(System.monotonic_time() - started, :native, :microsecond)
  end

  defp extension_of(name) do
    name |> Path.extname() |> String.trim_leading(".")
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
