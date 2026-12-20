defmodule SoundShelf.Library.ChapterWriteJobEventsTest do
  @moduledoc """
  Filtering, publication resilience and Lifeline projection of the chapter
  job settlement listener.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteJobEvents
  alias SoundShelf.Library.ChapterWriteWorker

  @worker "SoundShelf.Library.ChapterWriteWorker"
  @queue "chapters"

  test "foreign, malformed and non-settlement job events are ignored" do
    audiobook_id = Ash.UUIDv7.generate()

    ignored = [
      {[:oban, :job, :stop], %{state: :success, job: job(audiobook_id, worker: "OtherWorker")}},
      {[:oban, :job, :stop], %{state: :success, job: job(audiobook_id, queue: "imports")}},
      {[:oban, :job, :stop], %{state: :cancelled, job: job(audiobook_id, args: %{})}},
      {[:oban, :job, :exception], %{state: :discard, job: job("not-a-uuid")}},
      {[:oban, :job, :exception], %{state: :discard, job: job(Ecto.UUID.generate())}},
      {[:oban, :job, :exception], %{state: :failure, job: job(audiobook_id)}},
      {[:oban, :job, :stop], %{state: :snoozed, job: job(audiobook_id)}},
      {[:oban, :job, :exception], %{state: :discard, job: %{queue: @queue, worker: @worker}}}
    ]

    for {event, metadata} <- ignored do
      assert :ok = handle_event(event, %{}, metadata, nil)
    end

    refute_received {:chapters_changed, _audiobook_id}
  end

  test "a completed chapter job announces its audiobook after settlement" do
    audiobook_id = subscribe_audiobook()

    assert :ok =
             handle_event(
               [:oban, :job, :stop],
               %{},
               %{state: :success, job: job(audiobook_id)},
               nil
             )

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "an explicitly discarded restore job announces its audiobook after settlement" do
    audiobook_id = subscribe_audiobook()

    restore_job =
      job(audiobook_id, args: %{"audiobook_id" => audiobook_id, "operation" => "restore"})

    assert :ok =
             handle_event(
               [:oban, :job, :stop],
               %{},
               %{state: :discard, job: restore_job},
               nil
             )

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "an exhausted job discarded on the exception event announces its audiobook" do
    audiobook_id = subscribe_audiobook()

    assert :ok =
             handle_event(
               [:oban, :job, :exception],
               %{},
               %{state: :discard, job: job(audiobook_id)},
               nil
             )

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "a publication failure does not prevent the next settlement announcement" do
    audiobook_id = subscribe_audiobook()

    Process.put({ChapterWriteJobEvents, :notify_chapters_changed}, fn _audiobook_id ->
      {:error, :pubsub_unavailable}
    end)

    metadata = %{state: :discard, job: job(audiobook_id)}

    log =
      capture_log(fn ->
        :telemetry.execute([:oban, :job, :exception], %{}, metadata)
      end)

    assert log =~ "event=chapter_settlement_announcement_refused"
    refute_received {:chapters_changed, _audiobook_id}
    Process.delete({ChapterWriteJobEvents, :notify_chapters_changed})

    # The first failure did not raise through telemetry and detach the
    # handler: the same settlement event through the real telemetry path is
    # announced after publication recovers.
    :telemetry.execute([:oban, :job, :exception], %{}, metadata)

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "a failed Lifeline lookup does not prevent the next ordinary settlement" do
    audiobook_id = subscribe_audiobook()

    Process.put({ChapterWriteJobEvents, :lookup_audiobook_ids}, fn _job_ids ->
      raise "database unavailable"
    end)

    lifeline_metadata = %{
      plugin: Oban.Lifeline,
      discarded_jobs: [%{id: 123, queue: @queue, state: "discarded"}],
      rescued_jobs: []
    }

    log =
      capture_log(fn ->
        :telemetry.execute([:oban, :plugin, :stop], %{}, lifeline_metadata)
      end)

    assert log =~ "event=chapter_settlement_lookup_failed"
    refute_received {:chapters_changed, _audiobook_id}
    Process.delete({ChapterWriteJobEvents, :lookup_audiobook_ids})

    # The failed lookup was neither an empty lookup nor a telemetry-handler
    # exit. An ordinary later settlement still arrives through the attached
    # handler after the database problem is gone.
    ordinary_metadata = %{state: :discard, job: job(audiobook_id)}
    :telemetry.execute([:oban, :job, :exception], %{}, ordinary_metadata)

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "a Lifeline discard on the chapters queue announces the settled audiobook" do
    audiobook_id = subscribe_audiobook()

    assert {:ok, job_record} =
             %{"audiobook_id" => audiobook_id}
             |> ChapterWriteWorker.new()
             |> Oban.insert()

    metadata = %{
      plugin: Oban.Lifeline,
      discarded_jobs: [%{id: job_record.id, queue: @queue, state: "discarded"}],
      rescued_jobs: []
    }

    assert :ok = handle_event([:oban, :plugin, :stop], %{}, metadata, nil)

    assert_received {:chapters_changed, ^audiobook_id}
  end

  test "Lifeline rescues, foreign queues and malformed metadata are ignored" do
    audiobook_id = Ash.UUIDv7.generate()

    assert {:ok, job_record} =
             %{"audiobook_id" => audiobook_id}
             |> ChapterWriteWorker.new()
             |> Oban.insert()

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

    refute_received {:chapters_changed, _audiobook_id}
  end

  defp handle_event(event, measurements, metadata, _config) do
    :telemetry.execute(event, measurements, metadata)
  end

  defp subscribe_audiobook do
    audiobook_id = Ash.UUIDv7.generate()
    Phoenix.PubSub.subscribe(SoundShelf.PubSub, Library.audiobook_topic!(audiobook_id))
    audiobook_id
  end

  defp job(audiobook_id, overrides \\ []) do
    Map.merge(
      %{args: %{"audiobook_id" => audiobook_id}, worker: @worker, queue: @queue},
      Map.new(overrides)
    )
  end
end
