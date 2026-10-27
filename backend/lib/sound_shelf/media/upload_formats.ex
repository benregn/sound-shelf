defmodule SoundShelf.Media.UploadFormats do
  @moduledoc "The single supported local-upload codec/container allowlist."

  @formats [
    %{extension: ".mp3", media_type: "audio/mpeg", demuxer: "mp3", codec: "mp3", brands: []},
    %{
      extension: ".m4a",
      media_type: "audio/mp4",
      demuxer: "mov",
      codec: "aac",
      brands: ["M4A ", "M4B ", "isom", "iso2", "mp41", "mp42"]
    }
  ]

  def all, do: @formats

  def for_path(path) do
    extension = path |> Path.extname() |> String.downcase()

    case Enum.find(@formats, &(&1.extension == extension)) do
      nil -> {:error, :unsupported_format}
      format -> {:ok, format}
    end
  end
end
