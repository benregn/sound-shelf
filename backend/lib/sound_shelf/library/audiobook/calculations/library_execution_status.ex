defmodule SoundShelf.Library.Audiobook.Calculations.LibraryExecutionStatus do
  @moduledoc """
  Projects the transient execution status of each record a read returns.
  """

  use Ash.Resource.Calculation

  alias SoundShelf.Library.Audiobook.Actions.ExecutionStatus

  # The projection reads active jobs in bounded batches, so a read of any
  # size still issues bounded job queries.
  @batch_size 64

  @impl Ash.Resource.Calculation
  def load(_query, _opts, _context),
    do: [:state, :activity, :last_error, :import_stage, :import_finished_at]

  @impl Ash.Resource.Calculation
  def calculate(records, _opts, _context) do
    records
    |> Enum.chunk_every(@batch_size)
    |> Enum.flat_map(&ExecutionStatus.for_records/1)
  end
end
