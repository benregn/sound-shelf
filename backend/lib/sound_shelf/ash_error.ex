defmodule SoundShelf.AshError do
  @moduledoc """
  Small shared classifiers for Ash errors.
  """

  @doc """
  Whether an invalid Ash error means the queried record is gone.

  Every other failure of the read is a failure of the store, not absence.
  """
  @spec not_found?(term()) :: boolean()
  def not_found?(%Ash.Error.Invalid{errors: errors}) when is_list(errors),
    do: Enum.any?(errors, &match?(%Ash.Error.Query.NotFound{}, &1))

  def not_found?(_error), do: false
end
