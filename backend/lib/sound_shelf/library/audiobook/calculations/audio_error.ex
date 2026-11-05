defmodule SoundShelf.Library.Audiobook.Calculations.AudioError do
  @moduledoc """
  Projects the stored audio error onto the fixed, allowlisted messages.

  A stored message of the import allowlist survives. Anything else, for
  example a raw diagnostic or a path that a caller stored, becomes the fixed
  internal error message. A missing error stays missing.
  """

  use Ash.Resource.Calculation

  alias SoundShelf.Library.ImportJobEvents

  @impl Ash.Resource.Calculation
  def load(_query, _opts, _context), do: [:last_error]

  @impl Ash.Resource.Calculation
  def calculate(records, _opts, _context),
    do: Enum.map(records, &ImportJobEvents.safe_message(&1.last_error))
end
