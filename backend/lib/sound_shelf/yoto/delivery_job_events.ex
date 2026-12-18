defmodule SoundShelf.Yoto.DeliveryJobEvents do
  @moduledoc """
  Announces the settlement of a Yoto delivery job.

  A delivery job can settle without writing the delivery row: a crash at
  playlist-create entry leaves `creating` intact and sends no worker
  notification, so an open page would keep its accepted presentation
  forever. Oban records the terminal job state in the database and then
  emits its job events, so when this listener runs, the settled state is
  already visible to the page's fresh read.

  Only the delivery worker of the `yoto` queue is handled: a completed,
  cancelled or discarded job publishes the same ID-only invalidation the
  worker itself uses, keyed by the audiobook of the delivery the job
  carried. A retryable failure is not a settlement, and every other
  worker, queue, state and malformed job shape is ignored. The listener
  never repairs, replays or mutates anything: the read of the delivery is
  the only database access, and a delivery that is gone settles nothing.

  If the event is lost — a VM crash can lose anything in flight — the
  persisted state stays authoritative and a reopened or reloaded page
  rebuilds from it. There is no scan, no timer and no extra process.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Yoto

  require Logger

  @handler_id "sound-shelf-yoto-delivery-job-events"
  @events [[:oban, :job, :stop], [:oban, :job, :exception]]
  @worker "SoundShelf.Yoto.DeliveryWorker"
  @queue "yoto"

  @doc """
  Attaches the one handler that announces delivery job settlements.

  The handler is attached before the queue starts, so the first settled
  job already has its announcement. Attaching it twice is not an error.
  """
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach_many(@handler_id, @events, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc """
  Handles one recorded job event.

  The projector is total: a settlement of the delivery worker on the
  delivery queue with a valid delivery ID yields the announcement, and
  every other input is ignored. A completion or cancellation arrives on
  the stop event, a discard on the exception event; a retryable failure
  leaves the job active and settles nothing.
  """
  @spec handle_event(list(), map(), map(), term()) :: :ok
  def handle_event(event, _measure, metadata, _config) when event in @events do
    case project(event, metadata) do
      {:announce, delivery_id} -> announce(delivery_id)
      :ignore -> :ok
    end

    :ok
  end

  def handle_event(_event, _measure, _metadata, _config), do: :ok

  defp project([:oban, :job, :stop], metadata) do
    case metadata do
      %{state: state, job: job} when state in [:success, :cancelled] -> identity(job)
      _other -> :ignore
    end
  end

  defp project([:oban, :job, :exception], metadata) do
    case metadata do
      %{state: :discard, job: job} -> identity(job)
      _other -> :ignore
    end
  end

  defp project(_event, _metadata), do: :ignore

  # The delivery of the recorded job. Only the delivery worker of the
  # delivery queue is handled, and only a generated UUIDv7 identity is
  # accepted — canonicalized, so the value that reaches the read is always
  # the canonical form.
  defp identity(%{args: %{"delivery_id" => id}, worker: @worker, queue: @queue})
       when is_binary(id) do
    with {:ok, raw} <- Ecto.UUID.dump(id),
         {:ok, canonical} <- Ecto.UUID.load(raw),
         true <- String.at(canonical, 14) == "7" do
      {:announce, canonical}
    else
      _unmatched -> :ignore
    end
  end

  defp identity(_job), do: :ignore

  # The announcement needs the audiobook of the delivery, so the delivery
  # row is read once. A delivery that is gone has nothing to announce; any
  # other read failure is a bounded warning, because the persisted state
  # stays authoritative and the next read rebuilds from it.
  defp announce(delivery_id) do
    case Yoto.get_delivery(delivery_id) do
      {:ok, delivery} ->
        :ok = Yoto.notify_delivery_changed(delivery.audiobook_id)
        :ok

      {:error, error} ->
        if AshError.not_found?(error), do: :ok, else: refused(delivery_id)
    end
  end

  # The refusal is bounded: the delivery ID. No raw error, no job argument
  # and no provider detail ever reach the log.
  defp refused(delivery_id) do
    Logger.warning("event=delivery_settlement_read_refused id=#{delivery_id}")
    :ok
  end
end
