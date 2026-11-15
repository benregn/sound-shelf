defmodule SoundShelf.Library.UploadRetryTest do
  @moduledoc """
  A deliberate retry of a failed audiobook.

  The retry moves a failed audiobook back to processing and starts a fresh
  import for it. The transition and its job commit together, so a retry
  never leaves a processing audiobook without an import, and never leaves an
  import without its transition.
  """

  # The controlled database failure renames a table, so this file cannot run
  # beside other tests.
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Generator

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"
  @master_path "A. Writer/The Long Book/The Long Book.m4a"

  # The states the queue still owns.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  setup %{tmp_dir: tmp_dir} do
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "a deliberate retry starts a fresh import job", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    # the job of the first attempt completed, so the retry starts a new one
    finish_old_job(failed.id, "completed")

    assert {:ok, processing} = Library.retry(failed)

    # the transition is persisted
    assert processing.state == :processing
    assert processing.last_error == nil
    assert processing.activity == nil

    # the source, the book and the approved metadata did not change
    assert processing.id == audiobook.id
    assert processing.upload_path == audiobook.upload_path
    assert processing.storage_directory == audiobook.storage_directory
    assert processing.title == @title
    assert processing.author == @author
    assert processing.series == audiobook.series
    assert processing.source_url == audiobook.source_url
    assert processing.acquisition_kind == :upload

    # the fresh job is committed with the transition
    job = committed_job(processing.id)
    assert job.args == %{"audiobook_id" => processing.id}
    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.max_attempts == 3
    assert job.attempt == 0
    assert job.attempted_at == nil
    assert job.state == "available"

    # the completed job of the first attempt is kept as history beside the
    # fresh one
    assert [%Oban.Job{state: "completed", id: old_id}] = finished_jobs(processing.id)
    refute old_id == job.id

    # the persisted record agrees with the returned one
    persisted = Library.get_audiobook!(processing.id)
    assert persisted.state == :processing
    assert persisted.last_error == nil
    assert persisted.activity == nil
    assert persisted.upload_path == audiobook.upload_path
  end

  test "a refused job insertion rolls the retry back", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    # the job of the first attempt is over, and the test owns the table the
    # retry writes into
    Repo.delete_all(Oban.Job)

    # A controlled database failure: the job insert raises an undeclared
    # constraint violation. That is an unexpected failure, not a refusal —
    # it crashes the retry and unwinds the transaction; the caller decides.
    # Ash preserves the origin inside the Unknown error it re-raises.
    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_imports CHECK (worker <> 'SoundShelf.Library.ImportWorker')"
    )

    log =
      capture_log(fn ->
        assert_raise Ash.Error.Unknown, ~r/blocked_imports/, fn ->
          Library.retry(failed)
        end
      end)

    # nothing is reported as a refusal, and no raw diagnostics reach the log
    refute log =~ "import_enqueue_failed"
    refute log =~ "blocked_imports"

    # the transition was rolled back with its job
    persisted = Library.get_audiobook!(failed.id)
    assert persisted.state == :failed
    assert persisted.last_error == "the import failed"
    assert persisted.activity == nil

    # and no import was started
    assert Repo.aggregate(Oban.Job, :count) == 0
  end

  test "an active import job blocks a deliberate retry", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    # the job of the first attempt is still active
    assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)

    assert {:error, error} = Library.retry(failed)
    assert %Ash.Error.Invalid{} = error

    # the conflict is named, so the caller knows an import is already running
    assert message(error) =~ "an import job for this audiobook is already active"

    # the transition was rolled back, so the failed audiobook stays failed
    persisted = Library.get_audiobook!(failed.id)
    assert persisted.state == :failed
    assert persisted.last_error == "the import failed"
    assert persisted.activity == nil

    # and no second import was started
    assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)
    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "two callers that race for one failed audiobook start only one import", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    finish_old_job(failed.id)

    # Both callers hold the same failed record, as two clients that read it
    # before either of them retried would.
    parent = self()

    callers =
      for _attempt <- 1..2 do
        spawn(fn ->
          receive do
            :retry -> send(parent, {:retried, Library.retry(failed)})
          end
        end)
      end

    Enum.each(callers, &Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), &1))

    # The callers are released together, so they race for the transition.
    Enum.each(callers, &send(&1, :retry))

    results =
      for _caller <- callers,
          do:
            (receive do
               {:retried, result} -> result
             end)

    # exactly one caller owns the transition
    assert Enum.count(results, &match?({:ok, _record}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    # the loser was refused by the persisted state, not by a second import
    for {:error, error} <- results do
      refute message(error) =~ "already active"
    end

    # and exactly one import was started for it
    persisted = Library.get_audiobook!(failed.id)
    assert persisted.state == :processing
    assert persisted.last_error == nil

    assert [%Oban.Job{args: %{"audiobook_id" => id}}] = active_jobs(failed.id)
    assert id == failed.id
  end

  test "a record that is not failed cannot be retried" do
    audiobook = generate(audiobook())

    # a processing audiobook is never retried
    assert {:error, error} = Library.retry(audiobook)
    assert %Ash.Error.Invalid{} = error
    assert reload(audiobook).state == :processing

    # a ready audiobook is never retried
    {:ok, ready} =
      Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

    assert {:error, error} = Library.retry(ready)
    assert %Ash.Error.Invalid{} = error
    assert reload(audiobook).state == :ready

    # no retry started an import
    assert Repo.aggregate(Oban.Job, :count) == 1
  end

  test "a stale failed record cannot be retried twice", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    finish_old_job(failed.id)

    assert {:ok, _processing} = Library.retry(failed)

    # the stale record cannot start a second import
    assert {:error, error} = Library.retry(failed)
    assert %Ash.Error.Invalid{} = error

    # the stale record is refused by the persisted state
    refute message(error) =~ "already active"

    assert reload(audiobook).state == :processing
    assert [%Oban.Job{}] = active_jobs(failed.id)
  end

  test "a retried audiobook finishes from its retained source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "the import failed"})

    finish_old_job(failed.id)

    assert {:ok, processing} = Library.retry(failed)

    # the source of the failed attempt was retained, so the fresh import
    # works from it
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)

    assert :ok = ImportWorker.import_audiobook(processing.id, root: storage_root)

    ready = Library.get_audiobook!(processing.id)

    assert ready.state == :ready
    assert ready.master_path == reference.storage_directory <> "/The Long Book.mp3"
    assert ready.upload_path == nil
    assert ready.last_error == nil

    # the published master is a real file of the source's own format
    master = Path.join(storage_root, ready.master_path)
    assert File.regular?(master)

    assert {:ok, media} = Audio.probe(master)
    assert media.codec == "mp3"
    assert media.tags["title"] == @title
    assert media.tags["artist"] == @author
  end

  # A real staged upload: the durable copy stays, the original upload is gone.
  defp accept_upload(tmp_dir, storage_root, fixture) do
    extension = fixture |> Path.extname() |> String.trim_leading(".")
    upload = Path.join(tmp_dir, "upload.#{extension}")
    File.cp!(fixture, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: "book.#{extension}"},
               %{author: @author, title: @title},
               root: storage_root
             )

    File.rm!(upload)

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: @title, author: @author},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    {audiobook, reference}
  end

  # The test owns the state of the job of the first attempt: a deliberate
  # retry needs the old job to be over.
  defp finish_old_job(audiobook_id, state \\ "discarded") do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: state, attempted_at: DateTime.utc_now()])
  end

  # The committed job of one audiobook.
  defp committed_job(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.args["audiobook_id"] == ^audiobook_id and job.state in ^@active_states
      )

    Repo.one!(query)
  end

  # The jobs the queue still owns for one audiobook.
  defp active_jobs(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.args["audiobook_id"] == ^audiobook_id and job.state in ^@active_states
      )

    Repo.all(query)
  end

  # The finished jobs of one audiobook, kept as history.
  defp finished_jobs(audiobook_id) do
    query =
      from(job in Oban.Job,
        where:
          job.args["audiobook_id"] == ^audiobook_id and
            job.state in ["completed", "cancelled", "discarded"]
      )

    Repo.all(query)
  end

  defp reload(audiobook), do: Library.get_audiobook!(audiobook.id)

  # The safe messages of an invalid error.
  defp message(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, " ", &error_message/1)
  end

  defp error_message(%{message: message}) when is_binary(message), do: message
  defp error_message(error), do: Exception.message(error)
end
