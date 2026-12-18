defmodule SoundShelf.Yoto.Isolated do
  @moduledoc """
  Runs a small fallible operation in a supervised, unlinked task.

  The caller waits for the result, so ordering is unchanged. A raise inside
  the operation becomes a bounded error tuple instead of raising through the
  caller. This is the boundary used for operations whose caller must survive
  transient infrastructure failure, such as telemetry handlers and streaming
  upload requests.
  """

  @doc """
  Calls the function and returns its result, or a bounded error when the
  isolated process exits before returning one.

  A missing task supervisor is an error tuple as well: starting the
  supervisor before the queue means this is a shutdown or startup boundary,
  not an ordinary operation.
  """
  @spec call((-> result)) :: {:ok, result} | {:error, :isolated_exit | :supervisor_unavailable}
        when result: var
  def call(fun) when is_function(fun, 0) do
    if Process.whereis(SoundShelf.Yoto.TaskSupervisor) do
      task = Task.Supervisor.async_nolink(SoundShelf.Yoto.TaskSupervisor, fun)

      case Task.yield(task, :infinity) do
        {:ok, result} -> {:ok, result}
        {:exit, _reason} -> {:error, :isolated_exit}
        nil -> {:error, :isolated_exit}
      end
    else
      {:error, :supervisor_unavailable}
    end
  end
end
