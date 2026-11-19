defmodule SoundShelf.Library.ImportQueueTest do
  @moduledoc """
  One queue, one consumer, one import at a time.

  The test runs a real Oban queue with one consumer on the import queue.
  Two accepted uploads wait for it. The test holds the first import before
  its preparation starts, so the second one has to stay queued: it must not
  start and it must not prepare anything. The release lets the held import
  prepare, publish and clean up for real, and only then does the second
  import run. Both imports finish with a published master.

  The queue of this test runs a test-only worker that forwards to the real
  import worker with the trusted root of this test. The production dispatch
  itself is not proven here; the production worker is exercised by its own
  tests.

  The test is exclusive and runs in the shared SQL sandbox, so the queue's
  own processes use the connection of the test. The queue stops with the
  test, and no other test runs beside it.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportQueueTestWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}
  @moduletag timeout: 180_000

  @author "A. Writer"

  # The process that owns the queue of this test.
  @controller :sound_shelf_import_queue_test

  setup %{tmp_dir: tmp_dir} do
    Process.register(self(), @controller)
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "one consumer prepares one import at a time", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {first, first_reference} =
      accept_upload(tmp_dir, storage_root, "The First Book", "first.mp3")

    {second, second_reference} =
      accept_upload(tmp_dir, storage_root, "The Second Book", "second.mp3")

    # The queue of this test runs the test-only worker, which forwards to the
    # real import worker with the trusted root of this test.
    use_the_test_worker([first.id, second.id])

    start_queue()
    watch_finished_jobs()

    # the first import asks for its options and waits for the test
    assert_receive {:import_request, id, worker}, 10_000
    send(worker, {:import_options, options(id, storage_root)})

    assert_receive {:import_started, ^id, ^worker}, 10_000

    # the other import waits in the queue and prepared nothing
    waiting = if id == first.id, do: second, else: first
    assert job_state(id) == "executing"
    assert job_state(waiting.id) == "available"
    assert job_attempts(waiting.id) == 0
    assert Library.get_audiobook!(waiting.id).activity == nil
    assert Library.get_audiobook!(waiting.id).master_path == nil
    refute_receive {:import_request, _, _}, 1_200

    # the held import has not prepared anything yet
    assert Library.get_audiobook!(id).activity == nil

    # the release lets the held import run for real
    send(worker, {:import_release, id})

    assert_receive {:import_prepared, ^id}, 60_000
    assert_receive {:import_finished, ^id}, 60_000

    # the held import published a master and cleaned up its source
    held = Library.get_audiobook!(id)
    assert held.state == :ready
    assert held.activity == nil
    assert held.last_error == nil
    assert held.upload_path == nil

    # only now does the second import start: the queue runs one at a time
    assert_receive {:import_request, waiting_id, waiting_worker}, 60_000
    assert waiting_id == waiting.id

    # the first import is over, so its job is completed
    assert job_state(id) == "completed"

    send(waiting_worker, {:import_options, options(waiting_id, storage_root)})
    assert_receive {:import_started, ^waiting_id, ^waiting_worker}, 10_000
    send(waiting_worker, {:import_release, waiting_id})

    assert_receive {:import_prepared, ^waiting_id}, 60_000
    assert_receive {:import_finished, ^waiting_id}, 60_000

    # both imports published a real master and cleaned up their source
    for {audiobook, reference} <- [{first, first_reference}, {second, second_reference}] do
      ready = Library.get_audiobook!(audiobook.id)

      assert ready.state == :ready
      assert ready.activity == nil
      assert ready.last_error == nil
      assert ready.upload_path == nil
      assert ready.master_path == "#{@author}/#{ready.title}/#{ready.title}.mp3"

      master = Path.join(storage_root, ready.master_path)
      assert File.regular?(master)

      assert {:ok, media} = Audio.probe(master)
      assert media.codec == "mp3"
      assert media.tags["title"] == ready.title
      assert media.tags["artist"] == @author

      # the staged source of the import is gone
      source = Path.join(storage_root, reference.source_path)
      refute File.exists?(source)
    end

    # the queue finished both jobs
    assert_receive {:job_stopped, first_id, :success}, 10_000
    assert_receive {:job_stopped, second_id, :success}, 10_000
    assert first_id == first.id
    assert second_id == second.id
  end

  # A real staged upload: the durable copy stays, the original upload is gone.
  defp accept_upload(tmp_dir, storage_root, title, name) do
    fixture = MediaFixtures.mono_mp3(tmp_dir, name)
    upload = Path.join(tmp_dir, "upload-#{name}")
    File.cp!(fixture, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: name},
               %{author: @author, title: title},
               root: storage_root
             )

    File.rm!(upload)

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: title, author: @author},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    {audiobook, reference}
  end

  # The trusted options of one import: the storage root of this test and the
  # callback that reports the finished preparation.
  defp options(audiobook_id, storage_root) do
    test = self()

    [
      root: storage_root,
      before_cleanup: fn ->
        send(test, {:import_prepared, audiobook_id})
        :ok
      end
    ]
  end

  # The queue of this test runs the test-only worker.
  defp use_the_test_worker(audiobook_ids) do
    {count, _result} =
      Oban.Job
      |> where([job], job.args["audiobook_id"] in ^audiobook_ids)
      |> Repo.update_all(set: [worker: Atom.to_string(ImportQueueTestWorker)])

    assert count == 2
  end

  # Use the application's configured concurrency, with a short test refresh.
  defp start_queue do
    config = Application.fetch_env!(:sound_shelf, Oban)
    limit = config |> Keyword.fetch!(:queues) |> Keyword.fetch!(:imports)
    assert limit == 1

    {:ok, queue} =
      Oban.start_link(
        name: :sound_shelf_import_queue_test,
        repo: SoundShelf.Repo,
        engine: Oban.Engines.Basic,
        queues: [imports: [limit: limit, refresh_interval: 500]],
        plugins: false,
        dispatch_cooldown: 1,
        peer: {Oban.Peers.Isolated, [leader?: false]}
      )

    on_exit(fn -> stop_queue(queue) end)

    queue
  end

  # The queue of this test stops with the test.
  defp stop_queue(queue) do
    if Process.alive?(queue) do
      monitor = Process.monitor(queue)
      Process.exit(queue, :shutdown)

      receive do
        {:DOWN, ^monitor, :process, ^queue, _reason} -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  # The queue reports every finished job, so the test knows that the queue
  # itself finished an import.
  defp watch_finished_jobs do
    test = self()
    handler = "sound-shelf-import-queue-test-#{inspect(test)}"

    :telemetry.attach_many(
      handler,
      [[:oban, :job, :stop]],
      fn _event, _measurements, metadata, _config ->
        send(test, {:job_stopped, metadata.job.args["audiobook_id"], metadata.state})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  # The state of the job of an audiobook.
  defp job_state(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
    |> Map.fetch!(:state)
  end

  # The attempts the job of an audiobook made.
  defp job_attempts(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
    |> Map.fetch!(:attempt)
  end
end
