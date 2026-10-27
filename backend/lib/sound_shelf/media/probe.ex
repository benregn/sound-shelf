defmodule SoundShelf.Media.Probe do
  @moduledoc """
  Probe a trusted staged local path using a forced, narrow demuxer.

  MOV external data references and absolute aliases are explicitly disabled;
  protocols are restricted to local files. These controls are paired, not a
  claim that a file-protocol allowlist alone prevents nested local reads.
  Paths must already belong to the caller's storage boundary (T2).
  """

  alias SoundShelf.Media.Runner
  alias SoundShelf.Media.UploadFormats

  @type t :: %{
          codec: String.t(),
          container: String.t(),
          duration: float(),
          streams: [map()],
          tags: %{String.t() => String.t()},
          chapters: [map()],
          artwork: [map()]
        }

  @spec probe(String.t(), keyword()) :: {:ok, t()} | {:error, atom()}
  def probe(path, opts \\ []) do
    with {:ok, format} <- UploadFormats.for_path(path),
         executable when is_binary(executable) <-
           Keyword.get(opts, :executable, System.find_executable("ffprobe")),
         {:ok, output} <- Runner.run(executable, arguments(path, format), runner_options(opts)),
         false <- String.contains?(output.stderr, "Skipped opening external track"),
         {:ok, data} <- Jason.decode(output.stdout),
         {:ok, media} <- validate(data, format) do
      {:ok, media}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _ -> {:error, :invalid_media}
    end
  end

  defp runner_options(opts) do
    [
      timeout: Keyword.get(opts, :timeout, 30_000),
      output_limit: Keyword.get(opts, :output_limit, 1_048_576),
      diagnostic_limit: Keyword.get(opts, :diagnostic_limit, 262_144)
    ]
  end

  defp arguments(path, format) do
    isolation =
      if format.demuxer == "mov", do: ["-enable_drefs", "0", "-use_absolute_path", "0"], else: []

    ["-hide_banner", "-v", "warning", "-protocol_whitelist", "file", "-f", format.demuxer] ++
      isolation ++
      [
        "-show_entries",
        "format=format_name,duration:format_tags:stream=index,codec_name,codec_type,sample_rate,channels:stream_disposition=attached_pic:stream_tags:chapter=id,start_time,end_time:chapter_tags",
        "-of",
        "json",
        "-i",
        Path.expand(path)
      ]
  end

  defp validate(%{"format" => info, "streams" => streams} = data, format)
       when is_map(info) and is_list(streams) do
    audio = Enum.filter(streams, &(is_map(&1) and &1["codec_type"] == "audio"))

    with true <- Enum.all?(streams, &valid_stream?/1),
         true <- tags?(Map.get(info, "tags", %{})),
         chapters when is_list(chapters) <- Map.get(data, "chapters", []),
         true <- Enum.all?(chapters, &valid_chapter?/1),
         true <- container?(info, format),
         [stream] <- audio,
         true <- stream["codec_name"] == format.codec,
         duration_text when is_binary(duration_text) <- info["duration"],
         {duration, ""} when duration > 0 <- Float.parse(duration_text),
         rate_text when is_binary(rate_text) <- stream["sample_rate"],
         {rate, ""} when rate > 0 <- Integer.parse(rate_text),
         channels when is_integer(channels) and channels > 0 <- stream["channels"] do
      {:ok,
       %{
         codec: format.codec,
         container: format.demuxer,
         duration: duration,
         streams: Enum.map(streams, &stream_info/1),
         tags: Map.get(info, "tags", %{}),
         chapters: chapters,
         artwork: Enum.filter(streams, &(get_in(&1, ["disposition", "attached_pic"]) == 1))
       }}
    else
      _ -> {:error, :invalid_media}
    end
  end

  defp validate(_, _), do: {:error, :invalid_media}

  defp container?(%{"format_name" => name} = info, format) when is_binary(name) do
    format.demuxer in String.split(name, ",") and
      (format.brands == [] or get_in(info, ["tags", "major_brand"]) in format.brands)
  end

  defp container?(_, _), do: false

  defp valid_stream?(%{"index" => index, "codec_type" => type} = stream) do
    is_integer(index) and index >= 0 and is_binary(type) and
      is_map(Map.get(stream, "disposition", %{})) and
      (type != "video" or get_in(stream, ["disposition", "attached_pic"]) == 1) and
      tags?(Map.get(stream, "tags", %{}))
  end

  defp valid_stream?(_), do: false

  defp valid_chapter?(%{"id" => id, "start_time" => start, "end_time" => stop} = chapter)
       when is_integer(id) and is_binary(start) and is_binary(stop) do
    with {first, ""} when first >= 0 <- Float.parse(start),
         {last, ""} when last >= first <- Float.parse(stop) do
      tags?(Map.get(chapter, "tags", %{}))
    else
      _ -> false
    end
  end

  defp valid_chapter?(_), do: false

  defp tags?(tags) when is_map(tags),
    do: Enum.all?(tags, fn {key, value} -> is_binary(key) and is_binary(value) end)

  defp tags?(_), do: false

  defp stream_info(stream) do
    %{
      index: stream["index"],
      codec: stream["codec_name"],
      type: stream["codec_type"],
      sample_rate: stream["sample_rate"],
      channels: stream["channels"],
      tags: Map.get(stream, "tags", %{})
    }
  end
end
