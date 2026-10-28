defmodule SoundShelf.Media.Probe.SchemaValidation do
  @moduledoc false

  def positive_float_text(value, _opts) do
    case Float.parse(value) do
      {number, ""} when number > 0 -> :ok
      _ -> {:error, "must be positive numeric text"}
    end
  end

  def positive_integer_text(value, _opts) do
    case Integer.parse(value) do
      {number, ""} when number > 0 -> :ok
      _ -> {:error, "must be positive integer text"}
    end
  end

  def non_negative_float_text(value, _opts) do
    case Float.parse(value) do
      {number, ""} when number >= 0 -> :ok
      _ -> {:error, "must be non-negative numeric text"}
    end
  end
end

defmodule SoundShelf.Media.Probe.Stream do
  @moduledoc "One normalized stream reported by a media probe."

  @schema Zoi.struct(
            __MODULE__,
            %{
              index: Zoi.integer() |> Zoi.non_negative(),
              codec: Zoi.nullable(Zoi.string()),
              type: Zoi.string(),
              sample_rate: Zoi.nullable(Zoi.string()),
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

defmodule SoundShelf.Media.Probe.Result do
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

defmodule SoundShelf.Media.Probe do
  @moduledoc """
  Probe a trusted staged local path using a forced, narrow demuxer.

  MOV external data references and absolute aliases are explicitly disabled;
  protocols are restricted to local files. These controls are paired, not a
  claim that a file-protocol allowlist alone prevents nested local reads.
  Paths must already belong to the caller's storage boundary (T2).
  """

  alias SoundShelf.Media.Probe.{Result, SchemaValidation, Stream}
  alias SoundShelf.Media.Runner
  alias SoundShelf.Media.UploadFormats

  @tags Zoi.map(Zoi.string(), Zoi.string())
  @positive_float_text Zoi.string()
                       |> Zoi.refine({SchemaValidation, :positive_float_text, []})
  @positive_integer_text Zoi.string()
                         |> Zoi.refine({SchemaValidation, :positive_integer_text, []})
  @non_negative_float_text Zoi.string()
                           |> Zoi.refine({SchemaValidation, :non_negative_float_text, []})
  @stream Zoi.map(
            %{
              "index" => Zoi.integer() |> Zoi.non_negative(),
              "codec_type" => Zoi.string(),
              "codec_name" => Zoi.optional(Zoi.nullable(Zoi.string())),
              "sample_rate" => Zoi.optional(Zoi.nullable(@positive_integer_text)),
              "channels" => Zoi.optional(Zoi.nullable(Zoi.integer())),
              "tags" => Zoi.optional(@tags),
              "disposition" => Zoi.optional(Zoi.map())
            },
            unrecognized_keys: :preserve
          )
  @chapter Zoi.map(
             %{
               "id" => Zoi.integer(),
               "start_time" => @non_negative_float_text,
               "end_time" => @non_negative_float_text,
               "tags" => Zoi.optional(@tags)
             },
             unrecognized_keys: :preserve
           )
  @probe_schema Zoi.map(%{
                  "format" =>
                    Zoi.map(%{
                      "format_name" => Zoi.string(),
                      "duration" => @positive_float_text,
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
    raw_schema =
      Zoi.refine(@probe_schema, fn raw ->
        if valid_media?(raw, format), do: :ok, else: {:error, "invalid media"}
      end)

    with {:ok, raw} <- Zoi.parse(raw_schema, data),
         {:ok, result} <- Zoi.parse(Result.schema(), normalized_result(raw, format)) do
      {:ok, result}
    else
      _ -> {:error, :invalid_media}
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

  defp valid_media?(_, _), do: false

  defp valid_audio_streams?([stream], codec) do
    stream["codec_name"] == codec and
      is_binary(stream["sample_rate"]) and
      is_integer(stream["channels"]) and stream["channels"] > 0
  end

  defp valid_audio_streams?(_, _), do: false

  defp normalized_result(data, format) do
    info = data["format"]
    streams = data["streams"]
    chapters = Map.get(data, "chapters", [])
    {duration, ""} = Float.parse(info["duration"])

    %{
      codec: format.codec,
      container: format.demuxer,
      duration: duration,
      streams: Enum.map(streams, &stream_info/1),
      tags: Map.get(info, "tags", %{}),
      chapters: chapters,
      artwork: Enum.filter(streams, &(get_in(&1, ["disposition", "attached_pic"]) == 1))
    }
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
    with {first, ""} <- Float.parse(start),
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
