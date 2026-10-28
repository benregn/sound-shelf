defmodule SoundShelf.MediaFixtures do
  @moduledoc false

  def audio(root, extension, codec) do
    path = Path.join(root, "tone.#{extension}")

    {_, 0} =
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

    {_, 0} =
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

    {_, 0} =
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
