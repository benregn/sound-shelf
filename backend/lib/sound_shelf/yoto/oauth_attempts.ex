defmodule SoundShelf.Yoto.OAuthAttempts do
  @moduledoc """
  The pending Yoto authorization attempts of this installation.

  An attempt begins when the operator chooses Connect and ends when its
  callback matches once, when it expires, or when a fresh Connect replaces
  it. The store is a supervised in-memory map keyed by the opaque session
  binding that the browser session carries: the verifier never leaves the
  server, and an application restart invalidates every pending attempt —
  nothing else is lost, because no attempt outlives its short lifetime
  anyway.

  The store keeps one attempt per binding. `take/2` is the single atomic
  consumption point: only a callback whose session binding *and* state both
  match removes the attempt and reveals the verifier. A wrong-session or
  state-mismatched callback leaves the attempt untouched, so a forged or
  confused callback cannot destroy a legitimate in-flight connection, and
  a matched attempt can never be replayed — the second identical callback
  finds nothing.

  Attempt lifetimes compare monotonic time, never wall time. Expired
  entries are discarded lazily as the store is touched; the attempt volume
  of one private installation never justifies a sweeper process.

  The lifetime defaults to five minutes and reads application configuration
  on each write so a test can expire an attempt deterministically instead
  of sleeping. Production configuration never sets it.
  """

  use GenServer

  @default_ttl_seconds 300

  @typedoc "An opaque random value that binds one attempt to one browser session."
  @type binding :: String.t()

  @doc false
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Stores one pending attempt under its session binding, replacing any
  attempt already stored under that binding.
  """
  @spec put(binding(), String.t(), String.t()) :: :ok
  def put(binding, state, verifier)
      when is_binary(binding) and is_binary(state) and is_binary(verifier) do
    GenServer.call(__MODULE__, {:put, binding, state, verifier})
  end

  @doc """
  Atomically consumes the attempt of one binding when its state matches.

  Returns the verifier exactly once for a matching pair. A missing,
  expired, wrong-session or state-mismatched attempt answers `:error` and
  is not consumed — a mismatch cannot take a valid attempt away from its
  legitimate callback.
  """
  @spec take(binding(), String.t()) :: {:ok, String.t()} | :error
  def take(binding, state) when is_binary(binding) and is_binary(state) do
    GenServer.call(__MODULE__, {:take, binding, state})
  end

  @doc """
  Discards the attempt of one binding, however much lifetime it has left.

  A fresh Connect replaces the session's previous attempt: the old binding
  is dropped so one session never leaves two live attempts behind.
  """
  @spec drop(binding()) :: :ok
  def drop(binding) when is_binary(binding) do
    GenServer.call(__MODULE__, {:drop, binding})
  end

  @impl GenServer
  def init(_opts) do
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call({:put, binding, state, verifier}, _from, attempts) do
    now = System.monotonic_time(:millisecond)
    entry = %{state: state, verifier: verifier, expires_at: now + ttl_seconds() * 1000}

    {:reply, :ok, attempts |> sweep(now) |> Map.put(binding, entry)}
  end

  def handle_call({:take, binding, state}, _from, attempts) do
    now = System.monotonic_time(:millisecond)
    attempts = sweep(attempts, now)

    case Map.get(attempts, binding) do
      %{state: ^state, verifier: verifier} ->
        {:reply, {:ok, verifier}, Map.delete(attempts, binding)}

      _mismatched_or_missing ->
        {:reply, :error, attempts}
    end
  end

  def handle_call({:drop, binding}, _from, attempts) do
    {:reply, :ok, Map.delete(attempts, binding)}
  end

  defp sweep(attempts, now) do
    Map.filter(attempts, fn {_binding, %{expires_at: expires_at}} -> expires_at > now end)
  end

  defp ttl_seconds do
    :sound_shelf
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:ttl_seconds, @default_ttl_seconds)
  end
end
