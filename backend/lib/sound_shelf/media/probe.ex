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

  @tags Zoi.map(Zoi.string(), Zoi.string())
  @stream Zoi.map(
            %{
              "index" => Zoi.integer() |> Zoi.non_negative(),
              "codec_type" => Zoi.string(),
              "tags" => Zoi.optional(@tags),
              "disposition" => Zoi.optional(Zoi.map())
            },
            unrecognized_keys: :preserve
          )
  @chapter Zoi.map(
             %{
               "id" => Zoi.integer(),
               "start_time" => Zoi.string(),
               "end_time" => Zoi.string(),
               "tags" => Zoi.optional(@tags)
             },
             unrecognized_keys: :preserve
           )
  @probe_schema Zoi.map(%{
                  "format" =>
                    Zoi.map(%{
                      "format_name" => Zoi.string(),
                      "duration" => Zoi.string(),
                      "tags" => Zoi.optional(@tags)
                    }),
                  "streams" => Zoi.array(@stream),
                  "chapters" => Zoi.optional(Zoi.array(@chapter))
                })

  @type tags :: unquote(Zoi.type_spec(@tags))
  @type stream :: %{
          index: non_neg_integer(),
          type: String.t(),
          codec: term(),
          sample_rate: term(),
          channels: term(),
          tags: tags()
        }
  @type t :: %{
          codec: String.t(),
          container: String.t(),
          duration: float(),
          streams: [stream()],
          tags: tags(),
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

  defp validate(data, format) do
    with {:ok, %{"format" => info, "streams" => streams} = data} <- Zoi.parse(@probe_schema, data),
         true <- Enum.all?(streams, &artwork_only?/1),
         chapters = Map.get(data, "chapters", []),
         true <- Enum.all?(chapters, &ordered_chapter?/1),
         true <- container?(info, format),
         [stream] <- Enum.filter(streams, &(&1["codec_type"] == "audio")),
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

  defp container?(%{"format_name" => name} = info, format) when is_binary(name) do
    format.demuxer in String.split(name, ",") and
      (format.brands == [] or get_in(info, ["tags", "major_brand"]) in format.brands)
  end

  defp container?(_, _), do: false

  defp artwork_only?(stream) do
    stream["codec_type"] != "video" or get_in(stream, ["disposition", "attached_pic"]) == 1
  end

  defp ordered_chapter?(%{"start_time" => start, "end_time" => stop}) do
    with {first, ""} when first >= 0 <- Float.parse(start),
         {last, ""} when last >= first <- Float.parse(stop) do
      true
    else
      _ -> false
    end
  end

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
