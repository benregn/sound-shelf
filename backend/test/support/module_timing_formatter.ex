defmodule SoundShelf.ModuleTimingFormatter do
  @moduledoc """
  Records per-module wall-clock spans of the parallel test schedule.

  Appends one JSON object per line to `MODULE_TIMING_LOG` (default
  `tmp/module-timing.jsonl`): suite start/finish and every module's
  start/finish monotonic and wall timestamps. It is a passive event
  sink: it does not enable trace mode and does not alter scheduling.
  """

  use GenServer

  @impl GenServer
  def init(_opts) do
    path = System.get_env("MODULE_TIMING_LOG") || "tmp/module-timing.jsonl"
    path |> Path.dirname() |> File.mkdir_p!()
    File.write!(path, "", [:write])
    {:ok, %{path: path}}
  end

  @impl GenServer
  def handle_cast({:suite_started, _opts}, state) do
    log(state, %{event: "suite_started"})
    {:noreply, state}
  end

  def handle_cast({:module_started, test_module}, state) do
    log(state, %{event: "module_started", module: inspect(test_module.name)})
    {:noreply, state}
  end

  def handle_cast({:module_finished, test_module}, state) do
    log(state, %{
      event: "module_finished",
      module: inspect(test_module.name),
      tests: length(test_module.tests),
      state: inspect(test_module.state)
    })

    {:noreply, state}
  end

  def handle_cast({:suite_finished, times}, state) do
    log(state, %{event: "suite_finished", times: inspect(times)})
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp log(state, map) do
    now = DateTime.utc_now(:millisecond)

    entry =
      Map.merge(map, %{
        monotonic_us: System.convert_time_unit(System.monotonic_time(), :native, :microsecond),
        wall: DateTime.to_iso8601(now)
      })

    File.write!(state.path, Jason.encode!(entry) <> "\n", [:append])
  end
end
