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
  carried. A retryable failure is not a settlement. Oban's Lifeline does
  not emit a job event when it discards an orphaned executing job, so the
  plugin's own stop event is read as the same settlement signal; rescued
  jobs remain active and are not settlements. Every other worker, queue,
  state and malformed job shape is ignored. The listener never repairs,
  replays or mutates anything: reading the delivery and resolving the
  settled job IDs are its only database accesses, and a delivery that is
  gone settles nothing. Those fallible reads run in supervised unlinked
  tasks: an infrastructure exception becomes a bounded refusal and can never
  raise through telemetry and detach the handler.

  If the event is lost — a VM crash can lose anything in flight — the
  persisted state stays authoritative and a reopened or reloaded page
  rebuilds from it. There is no scan, no timer and no extra process.
  """

  use SoundShelf.ObanJobSettlement,
    handler_id: "sound-shelf-yoto-delivery-job-events",
    events: [[:oban, :job, :stop], [:oban, :job, :exception], [:oban, :plugin, :stop]],
    worker: "SoundShelf.Yoto.DeliveryWorker",
    queue: "yoto",
    args_key: "delivery_id"

  alias SoundShelf.AshError
  alias SoundShelf.Isolated
  alias SoundShelf.ObanJobActivity
  alias SoundShelf.ObanJobSettlement
  alias SoundShelf.PubSubBroadcast
  alias SoundShelf.Yoto

  require Logger

  # Lifeline metadata names jobs, not deliveries. One query resolves the
  # delivery IDs of the settled delivery-worker jobs; malformed or foreign
  # IDs are ignored exactly like malformed job events. The lookup runs in
  # isolation because a database exception must never raise through the
  # telemetry callback. A failed lookup is not treated as an empty lookup:
  # it announces nothing, logs the bounded refusal, and leaves the persisted
  # state exactly as it is.
  defp announce_jobs([]), do: :ok

  defp announce_jobs(job_ids) do
    case lookup_delivery_ids(job_ids) do
      {:ok, delivery_ids} ->
        Enum.each(delivery_ids, &announce_delivery_id/1)

      {:error, _reason} ->
        lookup_refused(job_ids)
    end
  end

  defp lookup_delivery_ids(job_ids) do
    lookup = lookup_fun()
    Isolated.call(fn -> lookup.(job_ids) end)
  end

  defp announce_delivery_id(delivery_id) do
    case ObanJobSettlement.canonical_uuid_v7(delivery_id) do
      {:ok, canonical} -> announce(canonical)
      :error -> :ok
    end
  end

  # Test seam only: the locked lookup is injected through the process
  # dictionary, the same pattern as the Req test seams. Production always
  # uses ObanJobActivity.args_values/4.
  defp lookup_fun do
    case Process.get({__MODULE__, :lookup_delivery_ids}) do
      fun when is_function(fun, 1) -> fun
      _none -> &ObanJobActivity.args_values(&1, @queue, @worker, @args_key)
    end
  end

  # The announcement needs the audiobook of the delivery, so the delivery
  # row is read once. A delivery that is gone has nothing to announce; any
  # other read failure is a bounded warning, because the persisted state
  # stays authoritative and the next read rebuilds from it. A publication
  # failure is bounded in the same way: it must never raise through the
  # telemetry handler and detach every later settlement.
  defp announce(delivery_id) do
    case read_delivery(delivery_id) do
      {:ok, delivery} ->
        case notify(delivery.audiobook_id) do
          :ok -> :ok
          {:error, _reason} -> announcement_refused(delivery_id)
        end

      {:error, error} ->
        if AshError.not_found?(error), do: :ok, else: refused(delivery_id)
    end
  end

  # Ash returns ordinary read errors, but database infrastructure failures
  # can raise. The read is isolated for the same reason as the Lifeline
  # lookup: the telemetry handler must survive them both.
  defp read_delivery(delivery_id) do
    with {:ok, result} <- Isolated.call(fn -> Yoto.get_delivery(delivery_id) end) do
      result
    end
  end

  # The refusal is bounded: the delivery ID. No raw error, no job argument
  # and no provider detail ever reach the log.
  defp refused(delivery_id) do
    Logger.warning("event=delivery_settlement_read_refused id=#{delivery_id}")
    :ok
  end

  defp announcement_refused(delivery_id) do
    Logger.warning("event=delivery_settlement_announcement_refused id=#{delivery_id}")
    :ok
  end

  defp lookup_refused(job_ids) do
    Logger.warning("event=delivery_settlement_lookup_failed count=#{length(job_ids)}")
    :ok
  end

  # Test seam only: the locked publication is injected through the process
  # dictionary, the same pattern as the Req test seams. Production uses the
  # resource's topic action and the same non-raising broadcast boundary as
  # the resource notifier.
  defp notify(audiobook_id) do
    case Process.get({__MODULE__, :notify_delivery_changed}) do
      fun when is_function(fun, 1) -> fun.(audiobook_id)
      _none -> publish(audiobook_id)
    end
  end

  defp publish(audiobook_id) do
    with {:ok, topic} <- delivery_topic(audiobook_id) do
      PubSubBroadcast.broadcast(
        SoundShelf.PubSub,
        topic,
        {:yoto_delivery_changed, audiobook_id}
      )
    end
  end

  defp delivery_topic(audiobook_id) do
    case Isolated.call(fn -> Yoto.delivery_topic!(audiobook_id) end) do
      {:ok, topic} when is_binary(topic) -> {:ok, topic}
      {:ok, _invalid} -> {:error, :topic_unavailable}
      {:error, reason} -> {:error, reason}
    end
  end
end
