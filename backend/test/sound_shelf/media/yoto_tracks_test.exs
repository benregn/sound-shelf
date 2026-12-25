defmodule SoundShelf.Media.YotoTracksTest do
  @moduledoc """
  Real MP3/AAC extraction checks: strict decode, duration, byte bound and
  pitch evidence that the requested boundary rather than merely its length
  was encoded.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Audio
  alias SoundShelf.Media.YotoTracks
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "extracts the requested boundary tones from MP3 and AAC sources", %{tmp_dir: root} do
    for {extension, codec} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      source = MediaFixtures.boundary_tone(root, extension, codec)
      {:ok, media} = Audio.probe(source)
      output = Path.join(root, "part.#{extension}")
      File.write!(output, "")

      interval = %{start_ms: 2_000, duration_ms: 2_000, final?: false}

      assert {:ok, prepared} = YotoTracks.extract(source, media, output, interval)
      assert prepared.size > 0
      assert prepared.size <= 100_000_000
      assert_in_delta prepared.media.duration, 2.0, 0.15

      {first_crossings, second_crossings} = pitch_halves(output)
      assert second_crossings / first_crossings > 1.6
      assert second_crossings / first_crossings < 2.4
    end
  end

  test "keeps the final tail through end of file", %{tmp_dir: root} do
    source = MediaFixtures.boundary_tone(root, "mp3", "libmp3lame")
    {:ok, media} = Audio.probe(source)
    output = Path.join(root, "final-part.mp3")
    File.write!(output, "")

    interval = %{start_ms: 5_000, duration_ms: 1_000, final?: true}

    assert {:ok, prepared} = YotoTracks.extract(source, media, output, interval)
    assert_in_delta prepared.media.duration, 1.0, 0.15

    {_first, second} = pitch_halves(output)
    assert second > 350
  end

  test "rejects an output that does not decode to the requested interval", %{tmp_dir: root} do
    source = MediaFixtures.boundary_tone(root, "mp3", "libmp3lame")
    {:ok, media} = Audio.probe(source)
    output = Path.join(root, "wrong-part.mp3")
    File.write!(output, "")

    impossible = %{start_ms: 2_000, duration_ms: 5_000, final?: false}
    assert {:error, :invalid_part} = YotoTracks.extract(source, media, output, impossible)
  end

  defp pitch_halves(path) do
    {pcm, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-i",
          path,
          "-map",
          "0:a:0",
          "-f",
          "f32le",
          "-ac",
          "1",
          "-ar",
          "44100",
          "-"
        ],
        stderr_to_stdout: false
      )

    samples = div(byte_size(pcm), 4)
    half_bytes = div(samples, 2) * 4
    <<first::binary-size(half_bytes), second::binary>> = pcm

    {positive_crossings(first), positive_crossings(second)}
  end

  defp positive_crossings(pcm), do: positive_crossings(pcm, false, 0)

  defp positive_crossings(<<sample::little-float-32, rest::binary>>, positive?, count) do
    now_positive? = sample > 0
    count = if now_positive? and not positive?, do: count + 1, else: count
    positive_crossings(rest, now_positive?, count)
  end

  defp positive_crossings(_rest, _positive?, count), do: count
end
