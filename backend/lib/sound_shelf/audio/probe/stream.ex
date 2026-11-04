defmodule SoundShelf.Audio.Probe.Stream do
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
