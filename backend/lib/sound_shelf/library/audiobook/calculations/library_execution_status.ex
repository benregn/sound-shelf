defmodule SoundShelf.Library.Audiobook.Calculations.LibraryExecutionStatus do
  @moduledoc """
  Projects execution labels for the bounded records Cinder has loaded on one page.
  """

  use Ash.Resource.Calculation

  alias SoundShelf.Library.Audiobook.Actions.ExecutionStatus

  @impl Ash.Resource.Calculation
  def load(_query, _opts, _context), do: [:state, :activity, :last_error]

  @impl Ash.Resource.Calculation
  def calculate(records, _opts, _context), do: ExecutionStatus.for_page(records)
end
