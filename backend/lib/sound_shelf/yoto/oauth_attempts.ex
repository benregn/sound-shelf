defmodule SoundShelf.Yoto.OAuthAttempts do
  @moduledoc """
  Holds short-lived, server-side PKCE attempts keyed by opaque session bindings.

  Matching and consumption are atomic. Attempts expire after five minutes by
  default, are pruned on writes and takes, and do not survive a process restart.
  """

  use GenServer

  @default_ttl_seconds 300

  @type binding :: String.t()

  @doc """
  Starts an empty attempt store, registered as this module unless `:name` is supplied.

  The public attempt operations address the default registered name.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Stores state and verifier under `binding`, replacing any attempt with that binding.

  The lifetime starts at this write; the verifier must not enter the browser session.
  """
  @spec put(binding(), String.t(), String.t()) :: :ok
  def put(binding, state, verifier)
      when is_binary(binding) and is_binary(state) and is_binary(verifier) do
    GenServer.call(__MODULE__, {:put, binding, state, verifier})
  end

  @doc """
  Returns the verifier once when both binding and state match an unexpired attempt.

  Returns `:error` for missing, expired or mismatched attempts. A state mismatch
  does not consume a valid attempt.
  """
  @spec take(binding(), String.t()) :: {:ok, String.t()} | :error
  def take(binding, state) when is_binary(binding) and is_binary(state) do
    GenServer.call(__MODULE__, {:take, binding, state})
  end

  @doc "Discards a pending attempt; returns `:ok` even if the binding is absent."
  @spec drop(binding()) :: :ok
  def drop(binding) when is_binary(binding) do
    GenServer.call(__MODULE__, {:drop, binding})
  end

  @doc "Initializes an empty store without restoring attempts from a previous process."
  @impl GenServer
  def init(_opts) do
    {:ok, %{}}
  end

  @doc "Serializes writes, state-matched consumption and removal of pending attempts."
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
