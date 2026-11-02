defmodule SoundShelf.Library.ImportJobRefreshTest do
  @moduledoc """
  The refresh relay turns committed import job changes into refresh hints.

  These tests run the real operations of the configured Oban instance inside
  the shared sandbox: real inserts, real engine fetches, stagings and
  rescues, real executor acks through the drained queue and the real public
  administrative operations. The handler's own publication is observed at
  the notifier's documented telemetry boundary: a job that announces
  audiobook ids on the refresh channel was identified and published.
  Whether Postgres delivers the notification is proven by the committed
  tests.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query
  import SoundShelf.Generator

  alias Oban.Job
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportJobRefresh
  alias SoundShelf.Library.ImportQueueTestWorker
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Library.Notifications
  alias SoundShelf.Repo

  @channel :import_refresh

  test "attaches one handler for the import job refresh events" do
    for event <- ~w(insert_job fetch_jobs stage_jobs rescue_jobs delete_job)a,
        suffix <- ~w(start stop exception)a do
      handlers = :telemetry.list_handlers([:oban, :engine, event, suffix])

      assert Enum.count(handlers, &(&1.id == "sound-shelf-import-job-refresh")) ==
               expected_handler_count(event, suffix)
    end
  end

  describe "the ordinary job transitions" do
    test "an inserted import job announces its audiobook" do
      book = generate(audiobook(title: "Inserted Book"))

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, _job} = book.id |> import_job() |> Oban.insert()
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "inserted import jobs announce their audiobooks" do
      first = generate(audiobook(title: "First Book"))
      second = generate(audiobook(title: "Second Book"))

      {_result, payloads} =
        capture_notifications(fn ->
          assert 2 ==
                   [import_job(first.id), import_job(second.id)]
                   |> Oban.insert_all()
                   |> length()
        end)

      assert [%{audiobook_ids: ids}] = payloads
      assert Enum.sort(ids) == Enum.sort([first.id, second.id])
    end

    test "a fetched job announces its audiobook" do
      book = generate(audiobook())

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, {_meta, [_job]}} = fetch_jobs()
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "a staged job announces its audiobook" do
      book = generate(audiobook())
      set_job(book.id, state: "scheduled", scheduled_at: ~U[2020-01-01 00:00:00.000000Z])

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, [_staged]} =
                   Oban.Engine.stage_jobs(Oban.config(), Job, limit: 10)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "a rescued job announces its audiobook" do
      book = generate(audiobook())

      set_job(book.id,
        state: "executing",
        attempted_at: DateTime.utc_now() |> DateTime.shift(hour: -1)
      )

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, [_rescued]} =
                   Oban.Engine.rescue_jobs(Oban.config(), Job, rescue_after: 60_000)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "a completed job announces its audiobook" do
      book = generate(audiobook())

      # the import of a failed audiobook is already decided, so the attempt
      # completes instead of importing again
      assert {:ok, _failed} = Library.mark_failed(book, %{})

      {_result, payloads} =
        capture_notifications(fn ->
          assert %{success: 1} = drain()
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "a recorded failure announces its audiobook" do
      book = generate(audiobook())

      {_result, payloads} =
        capture_notifications(fn ->
          assert %{failure: 1} = drain()
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "an exhausted job announces its audiobook" do
      book = generate(audiobook())

      {_result, payloads} =
        capture_notifications(fn ->
          assert %{failure: 1} = drain()
          assert %{failure: 1} = drain()
          assert %{discard: 1} = drain()
        end)

      assert List.last(payloads) == %{audiobook_ids: [book.id]}
    end

    test "a snoozed job announces its audiobook" do
      book = generate(audiobook())
      job = executing_job(book.id)

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.Engine.snooze_job(Oban.config(), job, 60)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end

    test "a cancelled attempt announces its audiobook" do
      book = generate(audiobook())
      job = executing_job(book.id)

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.Engine.cancel_job(Oban.config(), job)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end
  end

  describe "the administrative operations" do
    test "a public single cancel announces its audiobook" do
      book = generate(audiobook())
      job = job_for(book.id)

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.cancel_job(Oban, job.id)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job.id).state == "cancelled"
    end

    test "a public bulk cancel announces only the import audiobooks" do
      book = generate(audiobook(title: "Cancelled Book"))
      other = generate(audiobook(title: "Also Cancelled"))
      foreign = insert_foreign_worker_job()

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, 3} =
                   Oban.cancel_all_jobs(
                     Oban,
                     from(job in Job, where: job.state == "available")
                   )
        end)

      assert [%{audiobook_ids: ids}] = payloads
      assert Enum.sort(ids) == Enum.sort([book.id, other.id])
      assert Repo.get(Job, foreign.id).state == "cancelled"
    end

    test "a public single retry announces its audiobook" do
      book = generate(audiobook())
      job = set_job(book.id, state: "discarded")

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.retry_job(Oban, job.id)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job.id).state == "available"
    end

    test "a suspended job announces its audiobook when it is retried" do
      book = generate(audiobook())

      assert {:ok, job} =
               book.id |> import_job(state: "suspended") |> Oban.insert()

      assert Repo.get(Job, job.id).state == "suspended"

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.retry_job(Oban, job.id)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job.id).state == "available"
    end

    test "a public bulk retry announces the retried audiobooks" do
      book = generate(audiobook(title: "Retried Book"))
      other = generate(audiobook(title: "Also Retried"))
      set_job(book.id, state: "discarded")
      set_job(other.id, state: "cancelled")

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, 2} =
                   Oban.retry_all_jobs(
                     Oban,
                     from(job in Job, where: job.state in ["discarded", "cancelled"])
                   )
        end)

      assert [%{audiobook_ids: ids}] = payloads
      assert Enum.sort(ids) == Enum.sort([book.id, other.id])
    end

    test "a job deleted by its id announces its audiobook" do
      book = generate(audiobook())
      job = job_for(book.id)

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.delete_job(Oban, job.id)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job.id) == nil
    end

    test "a job deleted by its record announces its audiobook" do
      book = generate(audiobook())
      job = job_for(book.id)

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.delete_job(Oban, job)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job.id) == nil
    end

    test "a bulk delete announces only the actually deleted audiobooks" do
      book = generate(audiobook(title: "Deleted Book"))
      kept = generate(audiobook(title: "Kept Book"))
      set_job(kept.id, state: "executing")

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, 1} =
                   Oban.delete_all_jobs(
                     Oban,
                     from(job in Job, where: job.args["audiobook_id"] in [^book.id, ^kept.id])
                   )
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
      assert Repo.get(Job, job_for(kept.id).id) != nil
    end

    test "an interrupted deletion drops its snapshot" do
      book = generate(audiobook())
      job = job_for(book.id)

      # the snapshot reads the matching rows for real, then the delete
      # itself fails on the narrowed queryable and the span raises
      assert_raise Postgrex.Error, fn ->
        Oban.Engine.delete_all_jobs(
          Oban.config(),
          from(job in Job, select: job.id)
        )
      end

      # the failed span kept nothing for a later event
      refute Enum.any?(Process.get(), &match?({{ImportJobRefresh, _ctx}, _value}, &1))

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.delete_job(Oban, job.id)
        end)

      assert payloads == [%{audiobook_ids: [book.id]}]
    end
  end

  describe "the refresh boundary" do
    test "jobs of other workers and other queues announce nothing" do
      book = generate(audiobook())
      foreign = insert_foreign_worker_job()

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, _job} =
                   %{"audiobook_id" => book.id}
                   |> ImportQueueTestWorker.new()
                   |> Oban.insert()

          assert {:ok, _job} = book.id |> import_job(queue: "other") |> Oban.insert()
          assert :ok = Oban.cancel_job(Oban, foreign.id)
        end)

      assert payloads == []
    end

    test "jobs of another Oban instance announce nothing" do
      book = generate(audiobook())
      job = set_job(book.id, state: "discarded")

      foreign_conf = %{Oban.config() | name: :other_oban}

      {_result, payloads} =
        capture_notifications(fn ->
          assert :ok = Oban.Engine.retry_job(foreign_conf, %Job{id: job.id})
        end)

      # the operation really ran on the shared repo, only its instance is
      # not this application's one
      assert Repo.get(Job, job.id).state == "available"
      assert payloads == []
    end

    test "a change that touches no import job announces nothing" do
      generate(audiobook())

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, []} = Oban.Engine.stage_jobs(Oban.config(), Job, limit: 10)

          assert {:ok, 0} =
                   Oban.cancel_all_jobs(
                     Oban,
                     from(job in Job,
                       where: job.args["audiobook_id"] == ^Ash.UUIDv7.generate()
                     )
                   )
        end)

      assert payloads == []
    end

    test "a job that is not an import job announces nothing even when it carries an id" do
      book = generate(audiobook())

      {_result, payloads} =
        capture_notifications(fn ->
          assert {:ok, job} =
                   %{"audiobook_id" => book.id}
                   |> ImportQueueTestWorker.new()
                   |> Oban.insert()

          assert :ok = Oban.delete_job(Oban, job.id)
        end)

      assert payloads == []
    end
  end

  describe "the refresh listener" do
    test "a channel notification broadcasts the id on the book and library topics" do
      book = generate(audiobook())

      :ok = Notifications.subscribe_audiobook(book.id)
      :ok = Notifications.subscribe_library()

      send(ImportJobRefresh, {:notification, @channel, %{"audiobook_ids" => [book.id]}})

      assert_receive %Phoenix.Socket.Broadcast{
        topic: book_topic,
        event: "import_refresh",
        payload: %{audiobook_id: book_id}
      }

      assert_receive %Phoenix.Socket.Broadcast{
        topic: library_topic,
        event: "import_refresh",
        payload: %{audiobook_id: library_book_id}
      }

      assert book_topic == Notifications.audiobook_topic(book.id)
      assert library_topic == Notifications.library_topic()
      assert book_id == book.id
      assert library_book_id == book.id
    end

    test "the refresh hint carries the audiobook id and nothing else" do
      book = generate(audiobook())

      :ok = Notifications.subscribe_audiobook(book.id)

      send(ImportJobRefresh, {:notification, @channel, %{"audiobook_ids" => [book.id]}})

      assert_receive %Phoenix.Socket.Broadcast{payload: payload}
      assert payload == %{audiobook_id: book.id}
    end

    test "messages of other channels and other payloads are ignored" do
      book = generate(audiobook())

      :ok = Notifications.subscribe_audiobook(book.id)
      :ok = Notifications.subscribe_library()

      send(ImportJobRefresh, {:notification, :insert, %{"audiobook_ids" => [book.id]}})
      send(ImportJobRefresh, {:notification, @channel, %{"other" => book.id}})
      send(ImportJobRefresh, :unexpected)

      refute_receive %Phoenix.Socket.Broadcast{}, 300
      assert ImportJobRefresh |> Process.whereis() |> Process.alive?()
    end
  end

  # The handlers for the two deletable spans also watch the span's start and
  # exception; every other event only watches the committed stop.
  defp expected_handler_count(event, suffix)
       when event in [:delete_job] and suffix in [:start, :exception],
       do: 1

  defp expected_handler_count(_event, :stop), do: 1

  defp expected_handler_count(_event, _suffix), do: 0

  # A real engine fetch of the imports queue: the same call the queue
  # producer makes. Only this test's jobs are visible to it.
  defp fetch_jobs do
    conf = Oban.config()
    {:ok, meta} = Oban.Engines.Basic.init(conf, queue: "imports", limit: 10)

    Oban.Engine.fetch_jobs(conf, meta, %{})
  end

  # The job of one audiobook, as the queue owns it.
  defp job_for(audiobook_id) do
    Job |> where([job], job.args["audiobook_id"] == ^audiobook_id) |> Repo.one!()
  end

  # An executing job with a real attempt, the state the executor acks from.
  defp executing_job(audiobook_id) do
    set_job(audiobook_id,
      state: "executing",
      attempt: 1,
      attempted_at: DateTime.utc_now(),
      attempted_by: [inspect(node()), "test"]
    )
  end

  # Updates the job of one audiobook and returns it reloaded.
  defp set_job(audiobook_id, updates) do
    job = job_for(audiobook_id)

    Job |> where([j], j.id == ^job.id) |> Repo.update_all(set: updates)

    Repo.get!(Job, job.id)
  end

  # A plain import job changeset for one audiobook.
  defp import_job(audiobook_id, opts \\ []) do
    ImportWorker.new(%{"audiobook_id" => audiobook_id}, opts)
  end

  # A real import-queue job of another worker: the queue owns it, but it is
  # not the import worker's job.
  defp insert_foreign_worker_job do
    assert {:ok, job} =
             %{"audiobook_id" => Ash.UUIDv7.generate()}
             |> ImportQueueTestWorker.new()
             |> Oban.insert()

    job
  end

  # Drains the imports queue, including the attempts that wait for their
  # backoff.
  defp drain do
    Oban.drain_queue(Oban, queue: :imports, with_scheduled: true)
  end

  # Runs the function while recording the payloads the relay publishes on
  # its own channel. The captured payload is the one the configured notifier
  # was asked to publish.
  defp capture_notifications(fun) do
    test = self()
    handler = "import-job-refresh-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:oban, :notifier, :notify, :stop],
      fn _event, _measurements, metadata, _config ->
        if metadata.channel == @channel do
          send(test, {:refresh_payload, metadata.payload})
        end
      end,
      nil
    )

    try do
      result = fun.()
      {result, collect_payloads([])}
    after
      :telemetry.detach(handler)
    end
  end

  defp collect_payloads(payloads) do
    receive do
      {:refresh_payload, payload} -> collect_payloads([payload | payloads])
    after
      0 -> Enum.reverse(payloads)
    end
  end
end
