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

  An opted-in `:on_ffmpeg_progress` callback of arity 2 receives
  `(runner_pid, event)` from the owner process, where event is
  `{:position, positive_integer_microseconds}` or `:clear`. Only that event
  crosses the capture boundary: no chunk, path, command detail, statistic or
  diagnostic. Positions come from complete recognized FFmpeg `-progress`
  reports on the diagnostic stream; a report contributes only a fully parsed
  positive `out_time_us` that increases strictly within the invocation. `N/A`,
  negative, zero, duplicate and regressing positions are ignored. A
  `progress=end` report clears the live position without publishing its
  timestamp, and no further samples are accepted for the invocation. Leaving
  the collector clears again on every exit path, before the TERM/KILL wait.

  Recognized progress reports are exempt from the diagnostic limit of an
  opted-in call: the latest complete report is parked with its byte offset
  in the retained diagnostic output and reinserted there at successful exit,
  so the final timestamp survives exactly as it does without the tap. The
  parked report is capped separately at 4 KiB. Every unrecognized byte still
  counts toward the diagnostic limit in its original order. Without the
  option the capture path is exactly the one it always was.
  """

  alias SoundShelf.Audio.FFmpegProgress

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

        collect(child, os_pid, owner, deadline, limits, %{stdout: [], stderr: []}, progress(opts))

      {:error, _reason} ->
        {:error, :command_failed}
    end
  end

  # The opted-in progress state of one invocation. Positions are tracked
  # per invocation: they increase strictly, `progress=end` clears and
  # freezes them, and the latest complete report stays parked with its
  # byte offset in the retained diagnostic output.
  defp progress(opts) do
    case Keyword.get(opts, :on_ffmpeg_progress) do
      callback when is_function(callback, 2) ->
        %{
          callback: callback,
          parser: FFmpegProgress.new(),
          parked: nil,
          stderr_size: 0,
          last_position: nil,
          ended: false
        }

      _not_opted_in ->
        nil
    end
  end

  defp collect(child, os_pid, owner, deadline, remaining, output, progress) do
    if System.monotonic_time(:millisecond) >= deadline do
      emit_clear(progress)
      terminate(child, os_pid)
      {:error, :timeout}
    else
      receive_output(child, os_pid, owner, deadline, remaining, output, progress)
    end
  end

  defp receive_output(child, os_pid, owner, deadline, remaining, output, progress) do
    receive do
      {:stderr, ^os_pid, bytes} when progress != nil ->
        case progress_stderr(bytes, remaining, output, progress) do
          {:ok, remaining, output, progress} ->
            collect(child, os_pid, owner, deadline, remaining, output, progress)

          :exceeded ->
            emit_clear(progress)
            terminate(child, os_pid)
            {:error, :output_limit}
        end

      {stream, ^os_pid, bytes} when stream in [:stdout, :stderr] ->
        if byte_size(bytes) > remaining[stream] do
          emit_clear(progress)
          terminate(child, os_pid)
          {:error, :output_limit}
        else
          output = Map.update!(output, stream, &[bytes | &1])
          remaining = Map.update!(remaining, stream, &(&1 - byte_size(bytes)))
          collect(child, os_pid, owner, deadline, remaining, output, progress)
        end

      {:EXIT, ^child, :normal} ->
        finish_normal(output, remaining, progress)

      {:EXIT, ^child, _reason} ->
        emit_clear(progress)
        {:error, :command_failed}

      {:DOWN, ^owner, :process, _caller, _reason} ->
        emit_clear(progress)
        terminate(child, os_pid)
        {:error, :caller_exited}
    after
      max(0, deadline - System.monotonic_time(:millisecond)) ->
        emit_clear(progress)
        terminate(child, os_pid)
        {:error, :timeout}
    end
  end

  # A successful exit. For an opted-in call the pending bytes of the
  # decoder flush through the diagnostic budget — an overrun fails the
  # invocation exactly as the same bytes would have in transit — and the
  # parked report returns to its byte offset in the retained output, so
  # the final timestamp is where the diagnostic readers expect it.
  defp finish_normal(output, _remaining, nil) do
    {:ok, join(output)}
  end

  defp finish_normal(output, remaining, progress) do
    {trailing, _parser} = FFmpegProgress.flush(progress.parser)

    case charge_stderr(trailing, remaining.stderr, output.stderr, progress.stderr_size) do
      {:ok, _remaining, stderr_chunks, _size} ->
        stderr = stderr_chunks |> Enum.reverse() |> IO.iodata_to_binary()
        stderr = insert_parked(stderr, progress.parked)
        stdout = output.stdout |> Enum.reverse() |> IO.iodata_to_binary()
        emit_clear(progress)
        {:ok, %{stdout: stdout, stderr: stderr}}

      :exceeded ->
        emit_clear(progress)
        {:error, :output_limit}
    end
  end

  defp insert_parked(stderr, nil), do: stderr

  defp insert_parked(stderr, {frame, offset}) do
    <<before_frame::binary-size(^offset), after_frame::binary>> = stderr
    before_frame <> frame <> after_frame
  end

  defp join(output) do
    Map.new(output, fn {stream, chunks} ->
      {stream, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
    end)
  end

  # The diagnostic bytes of an opted-in call pass through the incremental
  # decoder. Unrecognized bytes count toward the diagnostic limit in
  # their original order; complete recognized reports are exempt and
  # contribute their position to the callback.
  defp progress_stderr(bytes, remaining, output, progress) do
    {events, parser} = FFmpegProgress.feed(progress.parser, bytes)
    progress = %{progress | parser: parser}

    case progress_events(events, remaining.stderr, output.stderr, progress) do
      {:ok, stderr_remaining, stderr_chunks, progress} ->
        {:ok, %{remaining | stderr: stderr_remaining}, %{output | stderr: stderr_chunks}, progress}

      :exceeded ->
        :exceeded
    end
  end

  defp progress_events([], remaining, chunks, progress), do: {:ok, remaining, chunks, progress}

  defp progress_events([event | rest], remaining, chunks, progress) do
    case event do
      {:ordinary, bytes} ->
        case charge_stderr(bytes, remaining, chunks, progress.stderr_size) do
          {:ok, remaining, chunks, size} ->
            progress_events(rest, remaining, chunks, %{progress | stderr_size: size})

          :exceeded ->
            :exceeded
        end

      {:frame, frame_bytes, info} ->
        progress_events(rest, remaining, chunks, frame_progress(frame_bytes, info, progress))
    end
  end

  # Ordinary diagnostic bytes charge the remaining budget exactly like the
  # untapped capture path: once they cross it, the invocation fails.
  defp charge_stderr(bytes, remaining, chunks, size) do
    if byte_size(bytes) > remaining do
      :exceeded
    else
      {:ok, remaining - byte_size(bytes), [bytes | chunks], size + byte_size(bytes)}
    end
  end

  # One complete recognized report. It is always parked in place of the
  # previous one — whatever its position value — but only a fully parsed
  # positive and strictly increasing `out_time_us` becomes a live position.
  # A `progress=end` report clears the position and freezes the samples of
  # this invocation.
  defp frame_progress(frame_bytes, info, progress) do
    progress = %{progress | parked: {frame_bytes, progress.stderr_size}}

    case info.progress do
      :continue -> continue_progress(info, progress)
      :end -> end_progress(progress)
    end
  end

  # A `progress=continue` report: only a fully parsed positive and
  # strictly increasing `out_time_us` becomes a live position, and no
  # position moves after the end of the progress.
  defp continue_progress(_info, %{ended: true} = progress), do: progress

  defp continue_progress(info, progress) do
    case live_position(info.out_time_us, progress.last_position) do
      {:ok, position} ->
        progress.callback.(self(), {:position, position})
        %{progress | last_position: position}

      :error ->
        progress
    end
  end

  defp end_progress(progress) do
    progress.callback.(self(), :clear)
    %{progress | ended: true}
  end

  # The position of a report: positive, inside the signed 64-bit range a
  # genuine FFmpeg timestamp can take, and strictly increasing within the
  # invocation. `N/A`, zero, negative, duplicate and regressing values are
  # not positions.
  defp live_position(raw, last) do
    with {position, ""} <- Integer.parse(raw),
         true <- position > 0 and position <= 9_223_372_036_854_775_807,
         true <- last == nil or position > last do
      {:ok, position}
    else
      _not_a_live_position -> :error
    end
  end

  defp emit_clear(nil), do: :ok
  defp emit_clear(progress), do: progress.callback.(self(), :clear)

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
