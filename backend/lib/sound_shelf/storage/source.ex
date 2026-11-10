defmodule SoundShelf.Storage.Source do
  @moduledoc """
  The owned reference of a finished source inside a reservation.

  `SoundShelf.Storage.finish_source_attempt/3` returns it,
  `SoundShelf.Storage.stage_upload/3` and `SoundShelf.HLS.acquire/3` return
  it through, and the acceptance actions take it as their private source
  argument. It names values only: the storage operations resolve it against
  the owned marker on every use, so a reference is a claim, never proof.
  """

  @reference_keys [:audiobook_id, :source_path, :storage_directory]

  @enforce_keys [:audiobook_id, :storage_directory, :source_path]
  defstruct [:audiobook_id, :storage_directory, :source_path]

  @type t :: %__MODULE__{
          audiobook_id: String.t(),
          storage_directory: String.t(),
          source_path: String.t()
        }

  @doc """
  Answers the canonical fields of a source reference.

  A `%Source{}` and its plain-map equivalent are the same reference; any
  other extra or missing key is refused. The values themselves are checked
  by the caller's own rules.
  """
  @spec cast(term()) :: {:ok, map()} | :error
  def cast(%__MODULE__{} = reference), do: cast(Map.from_struct(reference))

  def cast(reference) when is_map(reference) do
    if reference |> Map.keys() |> Enum.sort() == @reference_keys do
      {:ok, Map.take(reference, @reference_keys)}
    else
      :error
    end
  end

  def cast(_reference), do: :error
end
