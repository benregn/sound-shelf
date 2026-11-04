defmodule SoundShelf.Audio.Probe.Result do
  @moduledoc "Validated, normalized results returned by `SoundShelf.Audio.Probe`."

  alias SoundShelf.Audio.Probe.Stream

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
