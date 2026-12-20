defmodule SoundShelf.Yoto.DeliveryJobEventsTest do
  @moduledoc """
  Filtering, publication resilience and Lifeline projection of the delivery
  settlement listener.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.PubSubBroadcast
  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.DeliveryJobEvents

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @worker "SoundShelf.Yoto.DeliveryWorker"
  @queue "yoto"

  test "foreign, malformed and non-settlement job events are ignored", %{tmp_dir: root} do
    {_fixture, delivery} = accepted_delivery(root)
    valid_id = delivery.id

    ignored = [
      {[:oban, :job, :stop], %{state: :success, job: job(valid_id, worker: "OtherWorker")}},
      {[:oban, :job, :stop], %{state: :success, job: job(valid_id, queue: "imports")}},
      {[:oban, :job, :stop], %{state: :cancelled, job: job(valid_id, args: %{})}},
      {[:oban, :job, :exception], %{state: :discard, job: job("not-a-uuid")}},
      {[:oban, :job, :exception], %{state: :discard, job: job(Ecto.UUID.generate())}},
      {[:oban, :job, :exception], %{state: :failure, job: job(valid_id)}},
      {[:oban, :job, :stop], %{state: :snoozed, job: job(valid_id)}},
      {[:oban, :job, :exception], %{state: :discard, job: %{queue: @queue, worker: @worker}}}
    ]

    for {event, metadata} <- ignored do
      assert :ok = handle_event(event, %{}, metadata, nil)
    end

    refute_received {:yoto_delivery_changed, _audiobook_id}
  end

  test "a cancelled delivery job announces its audiobook", %{tmp_dir: root} do
    {fixture, delivery} = accepted_delivery(root)
    subscribe_delivery(fixture.ready)

    assert :ok =
             handle_event(
               [:oban, :job, :stop],
               %{},
               %{state: :cancelled, job: job(delivery.id)},
               nil
             )

    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == fixture.ready.id
  end

  test "a publication failure does not prevent the next settlement announcement", %{tmp_dir: root} do
    {fixture, delivery} = accepted_delivery(root)
    subscribe_delivery(fixture.ready)

    Process.put({DeliveryJobEvents, :notify_delivery_changed}, fn _audiobook_id ->
      {:error, :pubsub_unavailable}
    end)

    metadata = %{state: :discard, job: job(delivery.id)}

    capture_log(fn ->
      :telemetry.execute([:oban, :job, :exception], %{}, metadata)
    end)

    refute_received {:yoto_delivery_changed, _audiobook_id}
    Process.delete({DeliveryJobEvents, :notify_delivery_changed})

    # The first failure did not raise through telemetry and detach the
    # handler: the same settlement event through the real telemetry path is
    # announced after publication recovers.
    :telemetry.execute([:oban, :job, :exception], %{}, metadata)

    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == fixture.ready.id
  end

  test "a raising publication does not prevent the next settlement announcement", %{tmp_dir: root} do
    {fixture, delivery} = accepted_delivery(root)
    subscribe_delivery(fixture.ready)

    # A real registry without PubSub metadata makes the real
    # Phoenix.PubSub.broadcast/3 raise when it reads the metadata. This is
    # the same failure shape as a registry in an inconsistent restart state,
    # without stopping the application's own PubSub for other tests.
    start_supervised!({Registry, keys: :duplicate, name: SoundShelf.PubSubWithoutMeta})

    raising_publication = fn audiobook_id ->
      PubSubBroadcast.broadcast(
        SoundShelf.PubSubWithoutMeta,
        Yoto.delivery_topic!(audiobook_id),
        {:yoto_delivery_changed, audiobook_id}
      )
    end

    Process.put({DeliveryJobEvents, :notify_delivery_changed}, raising_publication)

    metadata = %{state: :discard, job: job(delivery.id)}

    log =
      capture_log(fn ->
        assert {:error, _reason} = raising_publication.(fixture.ready.id)
        :telemetry.execute([:oban, :job, :exception], %{}, metadata)
      end)

    assert log =~ "event=delivery_settlement_announcement_refused"
    refute_received {:yoto_delivery_changed, _audiobook_id}
    Process.delete({DeliveryJobEvents, :notify_delivery_changed})

    # The raising broadcast was isolated from the telemetry handler: the
    # handler remains attached, and the same settlement is announced after
    # publication recovers.
    :telemetry.execute([:oban, :job, :exception], %{}, metadata)

    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == fixture.ready.id
  end

  test "a failed Lifeline lookup does not prevent the next ordinary settlement", %{tmp_dir: root} do
    {fixture, delivery} = accepted_delivery(root)
    subscribe_delivery(fixture.ready)
    job_record = delivery_job(delivery.id)

    Process.put({DeliveryJobEvents, :lookup_delivery_ids}, fn _job_ids ->
      raise "database unavailable"
    end)

    lifeline_metadata = %{
      plugin: Oban.Lifeline,
      discarded_jobs: [%{id: job_record.id, queue: @queue, state: "discarded"}],
      rescued_jobs: []
    }

    log =
      capture_log(fn ->
        :telemetry.execute([:oban, :plugin, :stop], %{}, lifeline_metadata)
      end)

    assert log =~ "event=delivery_settlement_lookup_failed"
    refute_received {:yoto_delivery_changed, _audiobook_id}
    Process.delete({DeliveryJobEvents, :lookup_delivery_ids})

    # The failed lookup was neither an empty lookup nor a telemetry-handler
    # exit. An ordinary later settlement still arrives through the attached
    # handler after the database problem is gone.
    ordinary_metadata = %{state: :discard, job: job(delivery.id)}
    :telemetry.execute([:oban, :job, :exception], %{}, ordinary_metadata)

    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == fixture.ready.id
  end

  test "a Lifeline discard on the delivery queue announces the settled delivery", %{tmp_dir: root} do
    {fixture, delivery} = accepted_delivery(root)
    subscribe_delivery(fixture.ready)
    job_record = delivery_job(delivery.id)

    metadata = %{
      plugin: Oban.Lifeline,
      discarded_jobs: [%{id: job_record.id, queue: @queue, state: "discarded"}],
      rescued_jobs: []
    }

    assert :ok = handle_event([:oban, :plugin, :stop], %{}, metadata, nil)

    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == fixture.ready.id
  end

  test "Lifeline rescues, foreign queues and malformed metadata are ignored", %{tmp_dir: root} do
    {_fixture, delivery} = accepted_delivery(root)
    job_record = delivery_job(delivery.id)

    ignored = [
      %{
        plugin: Oban.Lifeline,
        discarded_jobs: [],
        rescued_jobs: [%{id: job_record.id, queue: @queue, state: "available"}]
      },
      %{
        plugin: Oban.Lifeline,
        discarded_jobs: [%{id: job_record.id, queue: "imports", state: "discarded"}],
        rescued_jobs: []
      },
      %{
        plugin: Oban.Lifeline,
        discarded_jobs: [%{id: "not-an-id", queue: @queue}],
        rescued_jobs: []
      },
      %{
        plugin: Oban.Pruner,
        discarded_jobs: [%{id: job_record.id, queue: @queue}],
        rescued_jobs: []
      },
      %{plugin: Oban.Lifeline}
    ]

    for metadata <- ignored do
      assert :ok = handle_event([:oban, :plugin, :stop], %{}, metadata, nil)
    end

    refute_received {:yoto_delivery_changed, _audiobook_id}
  end

  defp handle_event(event, measurements, metadata, _config) do
    :telemetry.execute(event, measurements, metadata)
  end

  defp accepted_delivery(root) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "input-#{System.unique_integer([:positive])}")
    fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)
    DeliveryFixture.connect()

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)

    {fixture, delivery}
  end

  defp subscribe_delivery(ready) do
    Phoenix.PubSub.subscribe(SoundShelf.PubSub, Yoto.delivery_topic!(ready.id))
  end

  defp job(delivery_id, overrides \\ []) do
    %{
      args: Keyword.get(overrides, :args, %{"delivery_id" => delivery_id}),
      worker: Keyword.get(overrides, :worker, @worker),
      queue: Keyword.get(overrides, :queue, @queue)
    }
  end

  defp delivery_job(delivery_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id,
        limit: 1
      )

    Repo.one!(query)
  end
end
