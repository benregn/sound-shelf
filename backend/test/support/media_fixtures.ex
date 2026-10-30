defmodule SoundShelf.MediaFixtures do
  @moduledoc false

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

  def decorated(root, extension, codec) do
    metadata = Path.join(root, "chapters-#{extension}.txt")

    File.write!(
      metadata,
      ";FFMETADATA1\ntitle=Tagged tone\ncomment=RIFFdataWAVE\n[CHAPTER]\nTIMEBASE=1/1000\nSTART=0\nEND=1000\ntitle=Opening\n"
    )

    path = Path.join(root, "decorated.#{extension}")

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
          "mjpeg",
          "-disposition:v",
          "attached_pic",
          "-frames:v",
          "1",
          path
        ],
        stderr_to_stdout: true
      )

    path
  end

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
