defmodule SoundShelf.Library.Audiobook.Calculations.CoverWarning do
  @moduledoc """
  Projects the stored cover error onto the fixed warnings of the import path.

  A stored warning the import path writes survives. Anything else, for
  example a URL that a caller stored, becomes the generic warning. A missing
  warning stays missing.
  """

  use Ash.Resource.Calculation

  # The fixed cover warnings the import path writes.
  @cover_warnings [
    "supplied cover could not be fetched",
    "supplied cover could not be embedded; existing artwork was retained",
    "attached artwork uses an unsupported image codec and was not preserved"
  ]

  @generic_cover_warning "the cover could not be used"

  @impl Ash.Resource.Calculation
  def load(_query, _opts, _context), do: [:cover_error]

  @impl Ash.Resource.Calculation
  def calculate(records, _opts, _context) do
    Enum.map(records, fn
      %{cover_error: nil} -> nil
      %{cover_error: error} when error in @cover_warnings -> error
      _record -> @generic_cover_warning
    end)
  end
end
