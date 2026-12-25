defmodule SoundShelf.Yoto.ValidationOptions do
  @moduledoc """
  Shared trusted option extraction for Yoto acceptance validation changes.

  `probe` remains a narrow test seam: only an explicit caller-provided seam is
  forwarded because the production probe needs the master filename for format
  detection. `stat` defaults to the filesystem and is likewise internal test
  seam input, never user-controlled web input.
  """

  @doc "Returns the optional validated probe seam as keyword options."
  @spec probe_option(Ash.Changeset.t()) :: keyword()
  def probe_option(changeset) do
    case Ash.Changeset.get_argument(changeset, :probe) do
      nil -> []
      probe when is_function(probe, 1) -> [probe: probe]
    end
  end

  @doc "Returns the filesystem stat function or its validated test seam."
  @spec stat(Ash.Changeset.t()) :: (String.t() -> {:ok, File.Stat.t()} | {:error, atom()})
  def stat(changeset) do
    case Ash.Changeset.get_argument(changeset, :stat) do
      nil -> &File.stat/1
      stat when is_function(stat, 1) -> stat
    end
  end
end
