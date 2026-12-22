defmodule SoundShelf.Yoto.AppendWorker do
  @moduledoc """
  Thin Oban shell for Yoto append orchestration.

  The job carries only the append ID. Job argument validation and the
  worker timeout live here; the append flow itself is in
  `SoundShelf.Yoto.AppendOrchestrator` so it can be tested without
  Oban mechanics.
  """

  use Oban.Worker, queue: :yoto, max_attempts: 1

  @worker_timeout_ms 45 * 60 * 1_000

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"append_id" => append_id} = args})
      when is_binary(append_id) and map_size(args) == 1 do
    if valid_uuid?(append_id) do
      SoundShelf.Yoto.AppendOrchestrator.run(append_id)
    else
      {:error, :invalid_arguments}
    end
  end

  def perform(%Oban.Job{}), do: {:error, :invalid_arguments}

  @impl Oban.Worker
  def timeout(%Oban.Job{}), do: @worker_timeout_ms

  defp valid_uuid?(value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))
end
