defmodule SoundShelf.Yoto.DeliveryWorker do
  @moduledoc """
  Thin Oban shell for Yoto delivery orchestration.

  The job carries only the delivery ID. Job argument validation and the worker
  timeout live here; the delivery flow itself is in
  `SoundShelf.Yoto.DeliveryOrchestrator` so it can be tested without Oban
  mechanics.
  """

  use Oban.Worker, queue: :yoto, max_attempts: 1

  alias SoundShelf.Yoto.DeliveryOrchestrator

  @worker_timeout_ms 45 * 60 * 1_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"delivery_id" => delivery_id} = args})
      when is_binary(delivery_id) and map_size(args) == 1 do
    if valid_uuid?(delivery_id) do
      DeliveryOrchestrator.run(delivery_id)
    else
      {:error, :invalid_arguments}
    end
  end

  def perform(%Oban.Job{}), do: {:error, :invalid_arguments}

  @impl Oban.Worker
  def timeout(%Oban.Job{}), do: @worker_timeout_ms

  defp valid_uuid?(value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))
end
