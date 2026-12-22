defmodule SoundShelf.Yoto.AppendOrchestrator do
  @moduledoc """
  The worker-owned append flow.

  Implemented in Phase 2c. The shell exists so the worker module compiles
  and the uniqueness guard has a worker to reference.
  """

  require Logger

  @doc """
  Runs one append operation. Phase 2c implements the full flow.
  """
  @spec run(String.t()) :: :ok | {:error, atom()} | {:snooze, pos_integer()}
  def run(append_id) when is_binary(append_id) do
    Logger.warning("event=append_orchestrator_not_implemented id=#{append_id}")
    {:error, :not_implemented}
  end
end
