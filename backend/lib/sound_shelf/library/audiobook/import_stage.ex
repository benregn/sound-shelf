defmodule SoundShelf.Library.Audiobook.ImportStage do
  @moduledoc """
  The JSON type of one import-stage observation.

  It is the ordinary map type with one necessary addition: the private
  milestone action writes a fixed JSON object through a small SQL conditional,
  so identical observations keep their original timestamp without a second
  read or a race-prone compare-and-write in Elixir.
  """

  use Ash.Type.NewType, subtype_of: :map, constraints: []

  @impl Ash.Type
  def cast_atomic(value, constraints) do
    if Ash.Expr.expr?(value) do
      {:atomic, value}
    else
      Ash.Type.Map.cast_atomic(value, constraints)
    end
  end

  @impl Ash.Type
  def cast_stored(value, constraints) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, decoded} when is_map(decoded) -> Ash.Type.Map.cast_stored(decoded, constraints)
      _invalid -> :error
    end
  end

  def cast_stored(value, constraints), do: Ash.Type.Map.cast_stored(value, constraints)
end
