defmodule SoundShelf.Library.ChapterWrite.Actions.WritePlan do
  @moduledoc """
  The pure derivation of the chapters a write carries.

  The positions are sorted, numbered from one in playback order and converted
  to the seconds the media preparation expects. The codec decides the first
  start: MP3 preserves it, AAC/M4A writes zero because the muxer cannot carry
  a nonzero first chapter start. The review screen and the worker use this
  one derivation, so what the listener confirms is what lands in the file.
  """

  @spec run([integer()], String.t()) :: [map()]
  def run(positions_ms, codec) when is_list(positions_ms) and is_binary(codec) do
    chapters =
      positions_ms
      |> Enum.sort()
      |> Enum.with_index(1)
      |> Enum.map(fn {position_ms, number} ->
        %{start: position_ms / 1000, title: "Chapter #{number}"}
      end)

    adjust_first_start(chapters, codec)
  end

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so the write plan starts there too: the file then
  # carries exactly what the listener reviewed, and the first chapter keeps
  # its title instead of inventing an extra one.
  defp adjust_first_start([first | rest], "aac"), do: [%{first | start: 0.0} | rest]
  defp adjust_first_start(chapters, _codec), do: chapters
end
