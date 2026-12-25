defmodule SoundShelf.Library.ImportProgress do
  @moduledoc """
  The live FFmpeg progress of the import attempts running on this node.

  A small, locally named service keeps at most one latest snapshot per
  executing attempt, keyed by the exact `{audiobook_id, job_id, attempt,
  attempted_at}` tuple of the attempt the queue owns. The trusted worker
  callback reports `(pass, runner_pid, event)` here: `{:position,
  microseconds}` advances the snapshot and `:clear` removes it.

  A snapshot holds the allowlisted pass, the positive position, the worker
  and runner process identities and the server monotonic time of the last
  advancing sample — stamped at emission, never after a delayed mailbox
  message. Only the runner that sent a sample may replace or clear it: a
  first sample of a new live runner starts fresh, samples and clears of
  dead owners are ignored, and no late clear or monitor notification ever
  removes a replacement.

  Everything here is ephemeral and best effort. Position writes are casts;
  reads and clears are bounded non-linking requests, so a missing or stuck
  service costs a caller at most a few dozen milliseconds and never fails
  or restarts an import. A read whose latest sample is older than twenty
  seconds — four of the five-second reports — is discarded: a stalled
  position says nothing about the job. No history is kept, nothing is
  broadcast, and the snapshot is never an Ash attribute, an Oban
  checkpoint, a file or a job argument.
  """

  use GenServer

  # The bounded round trip of a read or a clear. The service is local, so
  # an answer is immediate; the bound only covers its absence.
  @request_timeout 50

  # A sample older than four of the five-second reports is not live.
  @max_age_ms 20_000

  @passes [
    :measure_source,
    :encode,
    :verify_candidate,
    :measure_verification_source,
    :verify_published
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, nil, Keyword.put_new(opts, :name, __MODULE__))
  end

  @impl GenServer
  def init(nil) do
    {:ok, %{snapshots: %{}, references: %{}}}
  end

  @doc """
  Reports one progress event of an executing attempt.

  This is the worker end of the trusted per-call media callback. `key` is
  the exact attempt identity, `pass` the allowlisted pass and `event` the
  runner's `{:position, microseconds}` or `:clear`. It never raises: the
  import must survive the loss of this service.
  """
  def report(key, pass, runner, worker, {:position, position})
      when is_pid(runner) and is_pid(worker) do
    advance(key, pass, position, runner, worker)
  end

  def report(key, _pass, runner, _worker, :clear) when is_pid(runner) do
    clear(key, runner)
  end

  def report(_key, _pass, _runner, _worker, _event), do: :ok

  @doc """
  Advances the snapshot of an attempt, stamped at emission.
  """
  def advance(key, pass, position, runner, worker, server \\ __MODULE__) do
    advance_at(key, pass, position, runner, worker, System.monotonic_time(:millisecond), server)
  end

  @doc false
  # The stamped cast. The observation time travels with the message, so a
  # delayed mailbox never makes a stale position look fresh.
  def advance_at(key, pass, position, runner, worker, stamp, server \\ __MODULE__) do
    cast(server, {:advance, key, pass, position, runner, worker, stamp})
  end

  @doc """
  Clears the snapshot of an attempt, but only when the clearing runner is
  the one that owns it. Best effort: an absent service keeps the import
  untouched.
  """
  def clear(key, runner, server \\ __MODULE__) do
    _reply = request(server, {:clear, key, runner})
    :ok
  end

  @doc """
  Reads the live position of an exact attempt.

  The projection carries the allowlisted pass and the positive microsecond
  position — never a process identity, a job reference or a timestamp.
  `nil` means there is no live position: no sample yet, a dead worker or
  runner, a cleared pass or a stalled report.
  """
  def read(key, server \\ __MODULE__) do
    request(server, {:read, key})
  end

  @impl GenServer
  def handle_cast({:advance, key, pass, position, runner, worker, stamp}, state) do
    if allowlisted?(pass) and is_integer(position) and position > 0 and Process.alive?(runner) do
      {:noreply, advance(state, key, pass, position, runner, worker, stamp)}
    else
      {:noreply, state}
    end
  end

  @impl GenServer
  def handle_call({:clear, key, runner}, _from, state) do
    state =
      case state.snapshots[key] do
        %{runner: ^runner} ->
          %{state | snapshots: Map.delete(state.snapshots, key)}

        _other_or_absent ->
          state
      end

    {:reply, :ok, state}
  end

  def handle_call({:read, key}, _from, state) do
    {:reply, projection(state.snapshots[key], System.monotonic_time(:millisecond)), state}
  end

  @impl GenServer
  def handle_info({:DOWN, reference, :process, _pid, _reason}, state) do
    case Map.pop(state.references, reference) do
      {nil, _references} ->
        {:noreply, state}

      {{key, runner}, references} ->
        state = %{state | references: references}

        state =
          case state.snapshots[key] do
            %{runner: ^runner} ->
              %{state | snapshots: Map.delete(state.snapshots, key)}

            _replaced_or_absent ->
              state
          end

        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A first sample of a new live runner starts fresh, even when the
  # previous owner of the attempt has not been reaped yet. Its monitor
  # cleans the snapshot up if the runner dies without a clear.
  defp advance(state, key, pass, position, runner, worker, stamp) do
    snapshot = %{
      pass: pass,
      position_us: position,
      runner: runner,
      worker: worker,
      stamp: stamp
    }

    state =
      case state.snapshots[key] do
        %{runner: ^runner} ->
          state

        _new_or_replacement_runner ->
          reference = Process.monitor(runner)
          %{state | references: Map.put(state.references, reference, {key, runner})}
      end

    put_in(state, [:snapshots, key], snapshot)
  end

  # The live projection of a snapshot. Both owners must be alive — the
  # worker proves the attempt still executes and the runner proves the
  # pass still decodes — and the last advancing sample must be fresh.
  defp projection(%{runner: runner, worker: worker, stamp: stamp} = snapshot, now) do
    if Process.alive?(runner) and Process.alive?(worker) and now - stamp <= @max_age_ms do
      %{pass: snapshot.pass, position_us: snapshot.position_us}
    else
      nil
    end
  end

  defp projection(_no_snapshot, _now), do: nil

  defp allowlisted?(pass) when pass in @passes, do: true
  defp allowlisted?({:calibrate, n}), do: is_integer(n) and n in 1..3
  defp allowlisted?(_pass), do: false

  # Position writes are fire-and-forget casts. A missing service is not an
  # error: the import is none the worse for losing its live display.
  defp cast(server, message) do
    GenServer.cast(server, message)
    :ok
  end

  # Bounded non-linking requests: the answer or `nil` inside fifty
  # milliseconds, never a link, never an exit propagated into the import
  # or the page. An absent server answers the request with an error tuple;
  # a stuck one simply lets the bound expire.
  defp request(server, message) do
    reference = :gen_server.send_request(server, message)

    case :gen_server.receive_response(reference, @request_timeout) do
      {:reply, reply} -> reply
      _timeout_or_absent -> nil
    end
  end
end
