defmodule SoundShelf.Yoto.AppendSweepWorker do
  @moduledoc """
  Thin Oban shell for the append reconciliation sweep.

  The sweep itself lives in `SoundShelf.Yoto.AppendSweep`; this worker only
  schedules it on the `maintenance` queue through the cron service. Its job
  arguments carry nothing: there is nothing an operator may tune about a
  reconciliation.
  """

  use Oban.Worker,
    queue: :maintenance,
    max_attempts: 3

  alias SoundShelf.Yoto.AppendSweep

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) when map_size(args) == 0 do
    AppendSweep.sweep()
    :ok
  end

  def perform(%Oban.Job{}), do: {:error, :invalid_arguments}
end
