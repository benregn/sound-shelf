defmodule SoundShelf.ObanJobSettlement do
  @moduledoc """
  Shared projection of Oban job-settlement telemetry.

  Oban records a terminal job state before emitting its job events. This
  module is the total, infrastructure-only projection shared by settlement
  listeners: it accepts only one exact worker and queue, canonical generated
  UUIDv7 identities and terminal states. A completion, cancellation or
  explicit discard arrives on the job stop event; an exhausted discard
  arrives on the exception event. A retryable failure leaves the job active
  and is not a settlement. Lifeline discards are projected as job IDs because
  the plugin event does not carry job arguments.

  The module owns no feature meaning. Callers own the argument key, the
  resolution of Lifeline IDs and every announcement.
  """

  @doc false
  defmacro __using__(options) do
    quote bind_quoted: [options: options] do
      @handler_id Keyword.fetch!(options, :handler_id)
      @events Keyword.fetch!(options, :events)
      @worker Keyword.fetch!(options, :worker)
      @queue Keyword.fetch!(options, :queue)
      @args_key Keyword.fetch!(options, :args_key)

      @doc """
      Attaches the listener's one settlement handler. Attaching it twice is
      not an error.
      """
      @spec attach() :: :ok
      def attach do
        SoundShelf.ObanJobSettlement.attach(@handler_id, @events, %{
          worker: @worker,
          queue: @queue,
          args_key: @args_key,
          announce: &announce/1,
          announce_jobs: &announce_jobs/1
        })
      end
    end
  end

  @doc """
  Attaches one telemetry handler for a settlement listener.

  Attaching the same handler twice is not an error.
  """
  @spec attach(String.t(), [list()], map()) :: :ok
  def attach(handler_id, events, listener)
      when is_binary(handler_id) and is_list(events) and is_map(listener) do
    %{
      worker: worker,
      queue: queue,
      args_key: args_key,
      announce: announce,
      announce_jobs: announce_jobs
    } = listener

    handler = fn event, _measurements, metadata, _config ->
      dispatch(event, metadata, worker, queue, args_key, announce, announce_jobs)
    end

    case :telemetry.attach_many(handler_id, events, handler, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc """
  Projects and dispatches one Oban event for one settlement listener.

  The listener supplies the announcement callbacks. Both callbacks run only
  for the projected settlement shapes; every ignored event still returns
  `:ok`, so listener handlers are total without repeating the same skeleton.
  """
  @spec dispatch(list(), map(), String.t(), String.t(), String.t(), (String.t() -> term()), (list(integer()) ->
                                                                                               term())) ::
          :ok
  def dispatch(event, metadata, worker, queue, args_key, announce, announce_jobs)
      when is_function(announce, 1) and is_function(announce_jobs, 1) do
    case project(event, metadata, worker, queue, args_key) do
      {:announce, identity} -> announce.(identity)
      {:settled_jobs, job_ids} -> announce_jobs.(job_ids)
      :ignore -> :ok
    end

    :ok
  end

  @doc """
  Projects one Oban event for one exact worker, queue and job argument key.

  The result is `{:announce, canonical_id}` for a direct job settlement,
  `{:settled_jobs, job_ids}` for Lifeline discards, and `:ignore` for every
  other shape.
  """
  @spec project(list(), map(), String.t(), String.t(), String.t()) ::
          {:announce, String.t()} | {:settled_jobs, [integer()]} | :ignore
  def project(event, metadata, worker, queue, args_key) do
    case event do
      [:oban, :job, :stop] ->
        job_settlement(metadata, worker, queue, args_key, [:success, :cancelled, :discard])

      [:oban, :job, :exception] ->
        job_settlement(metadata, worker, queue, args_key, [:discard])

      [:oban, :plugin, :stop] ->
        plugin_settlement(metadata, queue)

      _other_event ->
        :ignore
    end
  end

  @doc """
  Canonicalizes one generated UUIDv7 identity.

  Every other value is an error, including a syntactically valid UUID of
  another version.
  """
  @spec canonical_uuid_v7(term()) :: {:ok, String.t()} | :error
  def canonical_uuid_v7(id) when is_binary(id) do
    with {:ok, raw} <- Ecto.UUID.dump(id),
         {:ok, canonical} <- Ecto.UUID.load(raw),
         true <- String.at(canonical, 14) == "7" do
      {:ok, canonical}
    else
      _unmatched -> :error
    end
  end

  def canonical_uuid_v7(_id), do: :error

  defp job_settlement(metadata, worker, queue, args_key, terminal_states) do
    case metadata do
      %{state: state, job: job} ->
        if state in terminal_states do
          identity(job, worker, queue, args_key)
        else
          :ignore
        end

      _other ->
        :ignore
    end
  end

  # Only the exact worker and queue are a settlement of the listener's
  # feature. The untrusted identity is canonicalized here, so a crafted
  # binary never reaches a topic, a query or a log in its raw form.
  defp identity(%{args: args, worker: job_worker, queue: job_queue}, worker, queue, args_key)
       when is_map(args) and job_worker == worker and job_queue == queue do
    with {:ok, id} when is_binary(id) <- Map.fetch(args, args_key),
         {:ok, canonical} <- canonical_uuid_v7(id) do
      {:announce, canonical}
    else
      _unmatched -> :ignore
    end
  end

  defp identity(_job, _worker, _queue, _args_key), do: :ignore

  # The plugin event carries only the job ID, queue and state of each
  # rescued or discarded job. A discarded job on the listener's queue is a
  # settlement; a rescued job is active again and never settles anything.
  defp plugin_settlement(%{plugin: Oban.Lifeline} = metadata, queue) do
    {:settled_jobs, lifeline_discards(metadata, queue)}
  end

  defp plugin_settlement(_metadata, _queue), do: :ignore

  defp lifeline_discards(metadata, queue) do
    metadata
    |> Map.get(:discarded_jobs, [])
    |> List.wrap()
    |> Enum.flat_map(fn
      %{id: id, queue: ^queue} when is_integer(id) -> [id]
      _other -> []
    end)
  end
end
