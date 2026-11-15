defmodule SoundShelf.Library.UploadAcceptanceTest do
  @moduledoc """
  The trusted acceptance of a staged upload.

  A staged upload is accepted with the private reference of its reservation.
  The record then owns the reserved identity, the reserved directory and the
  staged source, and a rejected acceptance leaves nothing behind.
  """

  # The controlled database failure renames a table, so this file cannot run
  # beside other tests.
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.Audiobook.Actions.CleanupOutcome
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  setup %{tmp_dir: tmp_dir} do
    # The storage module creates its own private root.
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "accepts a staged upload after the original upload is removed", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    assert audiobook.id == reference.audiobook_id
    assert audiobook.storage_directory == reference.storage_directory
    assert audiobook.upload_path == reference.source_path
    assert audiobook.state == :processing
    assert audiobook.acquisition_kind == :upload

    # the staged source is kept for the worker that runs the import
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)

    # the acceptance commits the import job with the record
    assert [job] = Repo.all(Oban.Job)

    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.max_attempts == 3
    assert job.args == %{"audiobook_id" => audiobook.id}
    assert job.state == "available"
  end

  test "commits the record and its import job together", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    # the record is committed
    assert Library.get_audiobook!(audiobook.id).id == audiobook.id

    # and its job is committed with it, so a worker can never find a job
    # without its record
    assert [job] = Repo.all(Oban.Job)
    assert job.args == %{"audiobook_id" => audiobook.id}
    assert job.state == "available"
    assert job.attempt == 0
    assert job.attempted_at == nil
  end

  test "rolls the record back when the import job cannot be inserted", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # A controlled database failure: the job insert raises an undeclared
    # constraint violation. That is an unexpected failure, not a refusal —
    # it crashes the action and unwinds the transaction. Ash preserves the
    # origin inside the Unknown error it re-raises to the caller.
    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_imports CHECK (worker <> 'SoundShelf.Library.ImportWorker')"
    )

    assert_raise Ash.Error.Unknown, ~r/blocked_imports/, fn ->
      Library.accept_upload(
        %{title: "The Long Book", author: "A. Writer"},
        private_arguments: %{staged_source: reference, storage_root: storage_root}
      )
    end

    # the record was rolled back with its job
    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0

    # the crash leaves the outcome unknown, so the staged source is kept
    # for a later retry instead of being cleaned up as a rejection
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)
    assert reservation?(storage_root, reference)
  end

  test "rolls the record back when an active import job already exists", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # An active job for the same identity already exists.
    active_job =
      %{"audiobook_id" => reference.audiobook_id}
      |> Oban.Job.new(worker: "SoundShelf.Library.ImportWorker", queue: "imports")

    assert {:ok, existing} = Oban.insert(active_job)

    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    # the record was rolled back, so an audiobook never has two active jobs
    assert Library.list_audiobooks!().results == []
    assert [%Oban.Job{id: id}] = Repo.all(Oban.Job)
    assert id == existing.id

    # the conflict is a known rejection, so the staged source is cleaned up
    # after the transaction
    assert %Ash.Error.Invalid{} = error
    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
    refute reservation?(storage_root, reference)
  end

  test "rejects privileged input and removes the staged source", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer", state: :ready},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []

    # the rejected acceptance cleaned the staged source itself
    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
    refute reservation?(storage_root, reference)
  end

  test "removes the staged source through the caller path when the action never ran", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # A rejection that Ash finds before the transaction never reaches the
    # action's own cleanup, so the trusted caller runs the one cleanup path.
    assert {:error, error} =
             Library.accept_upload(%{title: "The Long Book", author: "A. Writer"})

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)

    assert {:ok, %CleanupOutcome{outcome: :cleaned}} =
             Library.cleanup_rejected_upload(private_arguments: %{reference: reference, storage_root: storage_root})

    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
    refute reservation?(storage_root, reference)
  end

  test "removes the staged source of a known rejection that rolls the record back", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # A known rejection: the metadata is incomplete, so the record is rolled
    # back and the staged source is removed.
    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []

    # a rejected record creates no job
    assert Repo.aggregate(Oban.Job, :count) == 0

    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
    refute reservation?(storage_root, reference)
  end

  test "keeps the staged source of an unknown database outcome", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # A controlled database failure: the record cannot be written.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT rejected_uploads CHECK (title <> 'The Long Book')")

    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    # The database could not say whether the record was written, so the
    # acceptance stays uncertain and the staged source is kept.
    assert %Ash.Error.Unknown{} = error
    assert Library.list_audiobooks!().results == []
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)
    assert reservation?(storage_root, reference)
  end

  test "keeps the staged source of an unknown outcome in the action hook itself", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # The installed action hook, exercised with an ambiguous database error.
    changeset =
      Ash.Changeset.for_create(
        Audiobook,
        :accept_upload,
        %{title: "The Long Book", author: "A. Writer"},
        private_arguments: %{staged_source: reference, storage_root: storage_root}
      )

    error =
      Ash.Error.Unknown.exception(
        errors: [Ash.Error.Unknown.UnknownError.exception(error: "database outcome unavailable")]
      )

    assert {:error, %Ash.Error.Unknown{}} =
             Ash.Changeset.run_after_transactions({:error, error}, changeset)

    # the staged source is kept, so the acceptance is never replayed blindly
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)
    assert reservation?(storage_root, reference)
  end

  test "keeps the source of a duplicate accepted identity", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    # the duplicate is a known rejection, and the committed identity keeps
    # its source
    assert %Ash.Error.Invalid{} = error

    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)
    assert Library.get_audiobook!(audiobook.id).id == audiobook.id
    assert Library.list_audiobooks!().results |> length() == 1

    # the duplicate enqueued no second job
    assert [%Oban.Job{args: %{"audiobook_id" => id}}] = Repo.all(Oban.Job)
    assert id == audiobook.id
  end

  test "logs a refused cleanup and keeps the reservation", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # an unexpected file keeps the reservation from being empty
    stray = Path.join([storage_root, reference.storage_directory, "stray.txt"])
    File.write!(stray, "stray")

    log =
      capture_log(fn ->
        assert {:ok, %CleanupOutcome{outcome: :refused, reason: :not_owned}} =
                 Library.cleanup_rejected_upload(private_arguments: %{reference: reference, storage_root: storage_root})
      end)

    assert log =~ "upload_acceptance_cleanup_refused"
    assert log =~ reference.audiobook_id
    refute log =~ "stray"
    assert File.exists?(stray)
  end

  test "keeps the staged source and reports an uncertain acceptance when the outcome cannot be read",
       %{
         tmp_dir: tmp_dir,
         storage_root: storage_root
       } do
    reference = stage_upload(tmp_dir, storage_root, "mp3")

    # the record cannot be written or read, so the outcome is unknown
    Repo.query!("ALTER TABLE audiobooks RENAME TO audiobooks_unreadable")

    assert {:error, error} =
             Library.accept_upload(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    assert %Ash.Error.Unknown{} = error

    # the staged source is kept, so the acceptance is never replayed blindly
    assert {:ok, _source} = Storage.resolve_source(reference, root: storage_root)

    Repo.query!("ALTER TABLE audiobooks_unreadable RENAME TO audiobooks")
  end

  defp reservation?(storage_root, reference) do
    storage_root |> Path.join(reference.storage_directory) |> File.exists?()
  end

  # A real staged upload: the durable copy stays, the original upload is gone.
  defp stage_upload(tmp_dir, storage_root, extension) do
    fixture_root = Path.join(tmp_dir, "fixtures")
    File.mkdir_p!(fixture_root)

    original = MediaFixtures.audio(fixture_root, extension, codec(extension))
    upload = Path.join(tmp_dir, "upload.#{extension}")
    File.cp!(original, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: "book.#{extension}"},
               %{author: "A. Writer", title: "The Long Book"},
               root: storage_root
             )

    File.rm!(upload)

    reference
  end

  defp codec("mp3"), do: "libmp3lame"
  defp codec("m4a"), do: "aac"
end
