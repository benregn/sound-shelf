defmodule SoundShelf.Storage.Source do
  @moduledoc """
  The named shape of a finished source reference inside a reservation.

  `SoundShelf.Storage.finish_source_attempt/3` returns the reference,
  `SoundShelf.Storage.stage_upload/3` and `SoundShelf.HLS.acquire/3` return
  it through, and the acceptance actions take it as their private source
  argument. It names values only: the storage operations resolve it against
  the owned marker on every use, so a reference is a claim, never proof.
  """

  @reference_keys [:audiobook_id, :source_path, :storage_directory]

  @typedoc """
  The exact three-key map of a source reference.

  Storage resolvers keep their own map tolerance: they extract the keys
  they need and revalidate ownership on every use, so a caller-facing map
  may carry additional keys past this type. The acceptance boundaries use
  `cast/1`, which requires exactly these keys.
  """
  @type t :: %{
          audiobook_id: String.t(),
          storage_directory: String.t(),
          source_path: String.t()
        }

  @doc """
  Answers the canonical fields of a source reference.

  Only the exact three-key map is accepted; any extra or missing key is
  refused. The shape gate checks keys only — the values themselves are
  checked by the caller's own rules.
  """
  @spec cast(term()) :: {:ok, map()} | :error
  def cast(reference) when is_map(reference) do
    if reference |> Map.keys() |> Enum.sort() == @reference_keys do
      {:ok, Map.take(reference, @reference_keys)}
    else
      :error
    end
  end

  def cast(_reference), do: :error
end
