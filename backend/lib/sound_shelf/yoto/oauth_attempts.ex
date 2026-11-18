defmodule SoundShelf.Yoto.OAuthAttempts do
  @moduledoc """
  Holds short-lived OAuth verifiers in server memory and atomically consumes each
  attempt once when its state returns from the provider.
  """
  use GenServer

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, :ok, Keyword.put(opts, :name, __MODULE__))

  def put(state, verifier, expires_at),
    do: GenServer.call(__MODULE__, {:put, state, verifier, expires_at})

  def take(state), do: GenServer.call(__MODULE__, {:take, state})

  @impl GenServer
  def init(:ok), do: {:ok, %{}}

  @impl GenServer
  def handle_call({:put, state, verifier, expires_at}, _from, attempts) do
    now = System.system_time(:second)
    attempts = Map.reject(attempts, fn {_state, {_verifier, expiry}} -> expiry < now end)
    {:reply, :ok, Map.put(attempts, state, {verifier, expires_at})}
  end

  def handle_call({:take, state}, _from, attempts) do
    {attempt, remaining} = Map.pop(attempts, state)
    {:reply, attempt, remaining}
  end
end
