defmodule SoundShelf.Media.Probe do
  @moduledoc """
  Probe a trusted staged local path after autodetection restricted to its one
  approved demuxer (1 MiB format probe, 5 MB/5 second analysis), then probe it
  again with that demuxer forced.

  MOV external data references and absolute aliases are explicitly disabled;
  protocols are restricted to local files. These controls are paired, not a
  claim that a file-protocol allowlist alone prevents nested local reads.
  Paths must already belong to the caller's storage boundary (T2).
  """

  defmodule Stream do
    @moduledoc "One normalized stream reported by a media probe."

    @schema Zoi.struct(
              __MODULE__,
              %{
                index: Zoi.integer() |> Zoi.non_negative(),
                codec: Zoi.nullable(Zoi.string()),
                type: Zoi.string(),
                sample_rate: Zoi.nullable(Zoi.integer()),
                channels: Zoi.nullable(Zoi.integer()),
                tags: Zoi.map(Zoi.string(), Zoi.string())
              },
              coerce: true
            )

    @type t :: unquote(Zoi.type_spec(@schema))
    @enforce_keys Zoi.Struct.enforce_keys(@schema)
    defstruct Zoi.Struct.struct_fields(@schema)

    def schema, do: @schema
  end

  defmodule Result do
    @moduledoc "Validated, normalized results returned by `SoundShelf.Media.Probe`."

    alias SoundShelf.Media.Probe.Stream

    @json_object Zoi.map(Zoi.string(), Zoi.any())
    @schema Zoi.struct(
              __MODULE__,
              %{
                codec: Zoi.string(),
                container: Zoi.string(),
                duration: Zoi.float() |> Zoi.positive(),
                streams: Zoi.array(Stream.schema()),
                tags: Zoi.map(Zoi.string(), Zoi.string()),
                chapters: Zoi.array(@json_object),
                artwork: Zoi.array(@json_object)
              },
              coerce: true
            )

    @type t :: unquote(Zoi.type_spec(@schema))
    @enforce_keys Zoi.Struct.enforce_keys(@schema)
    defstruct Zoi.Struct.struct_fields(@schema)

    def schema, do: @schema
  end

  alias SoundShelf.Media.Probe.Result
  alias SoundShelf.Media.Probe.Stream
  alias SoundShelf.Media.Runner
  alias SoundShelf.Media.UploadFormats

  @tags Zoi.map(Zoi.string(), Zoi.string())
  @positive_float Zoi.intersection([Zoi.string(), Zoi.float(coerce: true) |> Zoi.positive()])
  @positive_integer Zoi.intersection([Zoi.string(), Zoi.integer(coerce: true) |> Zoi.positive()])
  @non_negative_float Zoi.intersection([
                        Zoi.string(),
                        Zoi.float(coerce: true) |> Zoi.non_negative()
                      ])

  @stream Zoi.map(
            %{
              "index" => Zoi.integer() |> Zoi.non_negative(),
              "codec_type" => Zoi.string(),
              "codec_name" => Zoi.optional(Zoi.nullable(Zoi.string())),
              "sample_rate" => Zoi.optional(Zoi.nullable(@positive_integer)),
              "channels" => Zoi.optional(Zoi.nullable(Zoi.integer())),
              "tags" => Zoi.optional(@tags),
              "disposition" => Zoi.optional(Zoi.map())
            },
            unrecognized_keys: :preserve
          )
  @chapter Zoi.map(
             %{
               "id" => Zoi.integer(),
               "start_time" => @non_negative_float,
               "end_time" => @non_negative_float,
               "tags" => Zoi.optional(@tags)
             },
             unrecognized_keys: :preserve
           )
  @probe_schema Zoi.map(%{
                  "format" =>
                    Zoi.map(%{
                      "format_name" => Zoi.string(),
                      "duration" => @positive_float,
                      "tags" => Zoi.optional(@tags)
                    }),
                  "streams" => Zoi.array(@stream),
                  "chapters" => Zoi.optional(Zoi.array(@chapter))
                })

  @type tags :: unquote(Zoi.type_spec(@tags))
  @type stream :: Stream.t()
  @type t :: Result.t()

  @spec probe(String.t(), keyword()) :: {:ok, t()} | {:error, atom()}
  def probe(path, opts \\ []) do
    with {:ok, format} <- UploadFormats.for_path(path),
         executable when is_binary(executable) <-
           Keyword.get(opts, :executable, System.find_executable("ffprobe")),
         :ok <- detect_container(executable, path, format, runner_options(opts)),
         {:ok, output} <- Runner.run(executable, arguments(path, format), runner_options(opts)),
         false <- String.contains?(output.stderr, "Skipped opening external track"),
         {:ok, data} <- Jason.decode(output.stdout),
         {:ok, media} <- validate(data, format) do
      {:ok, media}
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_result -> {:error, :invalid_media}
    end
  end

  defp runner_options(opts) do
    [
      timeout: Keyword.get(opts, :timeout, 30_000),
      output_limit: Keyword.get(opts, :output_limit, 1_048_576),
      diagnostic_limit: Keyword.get(opts, :diagnostic_limit, 262_144)
    ]
  end

  defp detect_container(executable, path, format, runner_opts) do
    with {:ok, output} <-
           Runner.run(executable, detection_arguments(path, format), runner_opts),
         false <- String.contains?(output.stderr, "Skipped opening external track"),
         {:ok, %{"format" => %{"format_name" => name}}} <- Jason.decode(output.stdout),
         true <- is_binary(name),
         true <- format.demuxer in String.split(name, ",") do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _invalid_result -> {:error, :invalid_media}
    end
  end

  defp detection_arguments(path, format) do
    isolation =
      if format.demuxer == "mov", do: ["-enable_drefs", "0", "-use_absolute_path", "0"], else: []

    [
      "-hide_banner",
      "-v",
      "warning",
      "-protocol_whitelist",
      "file",
      "-format_whitelist",
      format.demuxer,
      "-formatprobesize",
      "1048576",
      "-probesize",
      "5000000",
      "-analyzeduration",
      "5000000"
    ] ++
      isolation ++
      ["-show_entries", "format=format_name", "-of", "json", "-i", Path.expand(path)]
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
    raw_schema =
      Zoi.refine(@probe_schema, fn raw ->
        if valid_media?(raw, format), do: :ok, else: {:error, "invalid media"}
      end)

    with {:ok, raw} <- Zoi.parse(raw_schema, data),
         {:ok, result} <- Zoi.parse(Result.schema(), normalized_result(raw, data, format)) do
      {:ok, result}
    else
      _invalid_result -> {:error, :invalid_media}
    end
  end

  defp valid_media?(%{"format" => info, "streams" => streams} = data, format) do
    chapters = Map.get(data, "chapters", [])
    audio_streams = Enum.filter(streams, &(&1["codec_type"] == "audio"))

    Enum.all?(streams, &artwork_only?/1) and
      Enum.all?(chapters, &ordered_chapter?/1) and
      container?(info, format) and
      valid_audio_streams?(audio_streams, format.codec)
  end

  defp valid_media?(_data, _format), do: false

  defp valid_audio_streams?([stream], codec) do
    stream["codec_name"] == codec and
      is_integer(stream["sample_rate"]) and stream["sample_rate"] > 0 and
      is_integer(stream["channels"]) and stream["channels"] > 0
  end

  defp valid_audio_streams?(_streams, _codec), do: false

  defp normalized_result(data, original, format) do
    info = data["format"]
    streams = data["streams"]
    original_streams = original["streams"]

    %{
      codec: format.codec,
      container: format.demuxer,
      duration: info["duration"],
      streams: Enum.map(streams, &stream_info/1),
      tags: Map.get(info, "tags", %{}),
      chapters: Map.get(original, "chapters", []),
      artwork: Enum.filter(original_streams, &(get_in(&1, ["disposition", "attached_pic"]) == 1))
    }
  end

  defp container?(%{"format_name" => name} = info, format) when is_binary(name) do
    format.demuxer in String.split(name, ",") and
      (format.brands == [] or get_in(info, ["tags", "major_brand"]) in format.brands)
  end

  defp container?(_info, _format), do: false

  defp artwork_only?(stream) do
    stream["codec_type"] != "video" or get_in(stream, ["disposition", "attached_pic"]) == 1
  end

  defp ordered_chapter?(%{"start_time" => start, "end_time" => stop})
       when is_number(start) and is_number(stop),
       do: stop >= start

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
