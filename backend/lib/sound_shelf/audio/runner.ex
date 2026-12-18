defmodule SoundShelf.Audio.Runner do
  @moduledoc """
  Bounded, shell-free execution of trusted executable paths and argument arrays.

  A disposable owner monitors the caller and links to erlexec's child handle.
  On timeout, output-limit failure, or caller exit, the runner sends TERM and
  waits up to one second for the direct child, then sends KILL and waits up to
  three seconds. An unacknowledged termination fails the invocation. erlexec
  owns OS process identity and reaping; its group cleanup does not guarantee
  descendant termination, and TERM-resistant descendants may survive. Output
  and deadlines are local to each invocation; raw failure diagnostics never
  escape.
  """

  @spec run(String.t(), [String.t()], keyword()) :: {:ok, map()} | {:error, atom()}
  def run(executable, args, opts \\ []) do
    if Enum.all?(
         [:timeout, :output_limit, :diagnostic_limit],
         &finite_limit?(Keyword.get(opts, &1, 1))
       ) do
      run_owned(executable, args, opts)
    else
      {:error, :invalid_limits}
    end
  end

  defp finite_limit?(value), do: is_integer(value) and value >= 0

  defp run_owned(executable, args, opts) do
    caller = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.flag(:trap_exit, true)
        owner = Process.monitor(caller)
        result = execute(executable, args, opts, owner)
        send(caller, {self(), result})
      end)

    receive do
      {^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {:error, :runner_failed}
    end
  end

  defp execute(executable, args, opts, owner) do
    exec_opts = [
      :stdout,
      :stderr,
      :kill_group,
      group: 0,
      kill_timeout: 1,
      stdin: :null,
      env: [
        :clear,
        {"SHELL", "/bin/sh"},
        {"HOME", System.get_env("HOME", "")},
        {"PATH", System.get_env("PATH", "")}
      ]
    ]

    case :exec.run_link([executable | args], exec_opts) do
      {:ok, child, os_pid} ->
        if observer = opts[:observer] do
          send(observer, {:media_process_started, self(), child, os_pid})
        end

        deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, 30_000)

        limits = %{
          stdout: Keyword.get(opts, :output_limit, 262_144),
          stderr: Keyword.get(opts, :diagnostic_limit, 262_144)
        }

        collect(child, os_pid, owner, deadline, limits, %{stdout: [], stderr: []})

      {:error, reason} ->
        require Logger

        Logger.warning(
          "media_runner_start_failed_debug event=media_runner_start_failed_debug reason=#{inspect(reason)}"
        )

        {:error, :command_failed}
    end
  end

  defp collect(child, os_pid, owner, deadline, remaining, output) do
    if System.monotonic_time(:millisecond) >= deadline do
      terminate(child, os_pid)
      {:error, :timeout}
    else
      receive_output(child, os_pid, owner, deadline, remaining, output)
    end
  end

  defp receive_output(child, os_pid, owner, deadline, remaining, output) do
    receive do
      {stream, ^os_pid, bytes} when stream in [:stdout, :stderr] ->
        if byte_size(bytes) > remaining[stream] do
          terminate(child, os_pid)
          {:error, :output_limit}
        else
          output = Map.update!(output, stream, &[bytes | &1])
          remaining = Map.update!(remaining, stream, &(&1 - byte_size(bytes)))
          collect(child, os_pid, owner, deadline, remaining, output)
        end

      {:EXIT, ^child, :normal} ->
        {:ok,
         Map.new(output, fn {stream, chunks} ->
           {stream, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
         end)}

      {:EXIT, ^child, reason} ->
        require Logger

        Logger.warning(
          "media_runner_failed_debug event=media_runner_failed_debug reason=#{inspect(reason)} stderr=#{inspect(output.stderr |> Enum.reverse() |> IO.iodata_to_binary())} stdout=#{inspect(output.stdout |> Enum.reverse() |> IO.iodata_to_binary())}"
        )

        {:error, :command_failed}

      {:DOWN, ^owner, :process, _caller, _reason} ->
        terminate(child, os_pid)
        {:error, :caller_exited}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        terminate(child, os_pid)
        {:error, :timeout}
    end
  end

  defp terminate(child, _os_pid) do
    # Signal through erlexec's owned handle, never a recycled raw OS PID.
    # stop/1 can lose exit notification when a short-lived process races a
    # group-stop request in erlexec 2.5.0; direct signals retain that notice.
    :exec.kill(child, :sigterm)

    receive do
      {:EXIT, ^child, _reason} -> :ok
    after
      1_000 ->
        :exec.kill(child, :sigkill)

        receive do
          {:EXIT, ^child, _reason} -> :ok
        after
          3_000 -> exit(:child_termination_unconfirmed)
        end
    end
  end
end
