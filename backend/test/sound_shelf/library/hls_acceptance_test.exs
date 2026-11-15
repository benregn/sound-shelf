defmodule SoundShelf.Library.HLSAcceptanceTest do
  @moduledoc """
  The trusted acceptance of an approved HLS import.

  An HLS import reserves its identity before the record is accepted. The
  record then owns the reserved identity and the reserved directory, it
  starts without a source because the recording is acquired later, and a
  rejected acceptance leaves no reservation behind.
  """

  # The controlled database failure renames a table, so this file cannot run
  # beside other tests.
  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.Audiobook.Actions.CleanupOutcome
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @playlist_url "https://media.example.com/book/playlist.m3u8"

  setup %{tmp_dir: tmp_dir} do
    # The storage module creates its own private root.
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "accepts a reserved HLS import and commits its import job", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:ok, audiobook} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert audiobook.id == reservation.audiobook_id
    assert audiobook.storage_directory == reservation.storage_directory
    assert audiobook.acquisition_kind == :hls
    assert audiobook.playlist_url == @playlist_url
    assert audiobook.state == :processing
    assert audiobook.activity == nil
    assert audiobook.master_path == nil

    # the recording is acquired later, so the record starts without a source
    assert audiobook.upload_path == nil

    # the record is committed
    assert Library.get_audiobook!(audiobook.id).id == audiobook.id

    # and its job is committed with it, so a worker can never find a job
    # without its record
    assert [job] = Repo.all(Oban.Job)

    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.max_attempts == 3
    assert job.args == %{"audiobook_id" => audiobook.id}
    assert job.state == "available"
    assert job.attempt == 0
  end

  test "accepts the optional approved metadata of an HLS import", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:ok, audiobook} =
             Library.accept_hls(
               %{
                 title: "The Long Book",
                 author: "A. Writer",
                 series: "A Series",
                 source_url: "https://example.com/books/the-long-book",
                 cover_image_url: "https://covers.example.com/book.jpg",
                 playlist_url: @playlist_url
               },
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert audiobook.series == "A Series"
    assert audiobook.source_url == "https://example.com/books/the-long-book"
    assert audiobook.cover_image_url == "https://covers.example.com/book.jpg"
    assert audiobook.cover_path == nil
  end

  test "accepts an HLS import without acquiring anything", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:ok, audiobook} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    # the acceptance requests nothing and acquires nothing: the reserved
    # directory holds only its owner marker
    assert storage_root
           |> Path.join(reservation.storage_directory)
           |> File.ls!() == [".sound-shelf-owner"]

    assert audiobook.upload_path == nil
  end

  test "rolls the record back when the import job cannot be inserted", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # A controlled database failure: the job insert raises an undeclared
    # constraint violation. That is an unexpected failure, not a refusal —
    # it crashes the action and unwinds the transaction. Ash preserves the
    # origin inside the Unknown error it re-raises to the caller.
    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_imports CHECK (worker <> 'SoundShelf.Library.ImportWorker')"
    )

    assert_raise Ash.Error.Unknown, ~r/blocked_imports/, fn ->
      Library.accept_hls(
        %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
        private_arguments: %{reservation: reservation, storage_root: storage_root}
      )
    end

    # the record was rolled back with its job
    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0

    # the crash leaves the outcome unknown, so the staged reservation is
    # kept for a later retry instead of being cleaned up as a rejection
    assert reservation?(storage_root, reservation)
  end

  test "rolls the record back when an active import job already exists", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # An active job for the same identity already exists.
    active_job =
      %{"audiobook_id" => reservation.audiobook_id}
      |> Oban.Job.new(worker: "SoundShelf.Library.ImportWorker", queue: "imports")

    assert {:ok, existing} = Oban.insert(active_job)

    assert {:error, error} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    # the record was rolled back, so an audiobook never has two active jobs
    assert Library.list_audiobooks!().results == []
    assert [%Oban.Job{id: id}] = Repo.all(Oban.Job)
    assert id == existing.id

    # the conflict is a known rejection, so the reservation is cleaned up
    assert %Ash.Error.Invalid{} = error
    refute reservation?(storage_root, reservation)
  end

  test "rejects privileged input and removes the reservation", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:error, error} =
             Library.accept_hls(
               %{
                 title: "The Long Book",
                 author: "A. Writer",
                 playlist_url: @playlist_url,
                 state: :ready
               },
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0

    # the rejected acceptance cleaned the reservation itself
    refute reservation?(storage_root, reservation)
  end

  test "rejects an invalid playlist URL and removes the reservation", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:error, error} =
             Library.accept_hls(
               %{
                 title: "The Long Book",
                 author: "A. Writer",
                 playlist_url: "http://media.example.com/book.m3u8"
               },
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0

    # the rejected acceptance cleaned the reservation itself
    refute reservation?(storage_root, reservation)
  end

  test "rejects a missing playlist URL and removes the reservation", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:error, error} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{errors: errors} = error

    assert Enum.any?(
             errors,
             &match?(%Ash.Error.Changes.Required{field: :playlist_url}, &1)
           )

    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0

    # the rejected acceptance cleaned the reservation itself
    refute reservation?(storage_root, reservation)
  end

  test "removes the reservation through the caller path when the action never ran", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # A rejection that Ash finds before the transaction never reaches the
    # action's own cleanup, so the trusted caller runs the one cleanup path.
    assert {:error, error} =
             Library.accept_hls(%{
               title: "The Long Book",
               author: "A. Writer",
               playlist_url: @playlist_url
             })

    assert %Ash.Error.Invalid{} = error
    assert Library.list_audiobooks!().results == []
    assert reservation?(storage_root, reservation)

    assert {:ok, %CleanupOutcome{outcome: :cleaned}} =
             Library.cleanup_rejected_hls(private_arguments: %{reservation: reservation, storage_root: storage_root})

    refute reservation?(storage_root, reservation)
  end

  test "keeps the reservation of an unknown database outcome", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # A controlled database failure: the record cannot be written.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT rejected_imports CHECK (title <> 'The Long Book')")

    assert {:error, error} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    # The database could not say whether the record was written, so the
    # acceptance stays uncertain and the reservation is kept.
    assert %Ash.Error.Unknown{} = error
    assert Library.list_audiobooks!().results == []
    assert reservation?(storage_root, reservation)
  end

  test "keeps the reservation of an unknown outcome in the action hook itself", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # The installed action hook, exercised with an ambiguous database error.
    changeset =
      Ash.Changeset.for_create(
        Audiobook,
        :accept_hls,
        %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
        private_arguments: %{reservation: reservation, storage_root: storage_root}
      )

    error =
      Ash.Error.Unknown.exception(
        errors: [Ash.Error.Unknown.UnknownError.exception(error: "database outcome unavailable")]
      )

    assert {:error, %Ash.Error.Unknown{}} =
             Ash.Changeset.run_after_transactions({:error, error}, changeset)

    # the reservation is kept, so the acceptance is never replayed blindly
    assert reservation?(storage_root, reservation)
  end

  test "keeps the reservation of a duplicate accepted identity", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    assert {:ok, audiobook} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert {:error, error} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    # the duplicate is a known rejection, and the committed identity keeps
    # its reservation
    assert %Ash.Error.Invalid{} = error

    assert Library.get_audiobook!(audiobook.id).id == audiobook.id
    assert Library.list_audiobooks!().results |> length() == 1
    assert reservation?(storage_root, reservation)

    # the duplicate enqueued no second job
    assert [%Oban.Job{args: %{"audiobook_id" => id}}] = Repo.all(Oban.Job)
    assert id == audiobook.id
  end

  test "logs a refused cleanup and keeps the reservation", %{
    storage_root: storage_root
  } do
    reservation = reserve(storage_root)

    # an unexpected file keeps the reservation from being empty
    stray = Path.join([storage_root, reservation.storage_directory, "stray.txt"])
    File.write!(stray, "stray")

    log =
      capture_log(fn ->
        assert {:ok, %CleanupOutcome{outcome: :refused, reason: :not_owned}} =
                 Library.cleanup_rejected_hls(
                   private_arguments: %{reservation: reservation, storage_root: storage_root}
                 )
      end)

    assert log =~ "hls_acceptance_cleanup_refused"
    assert log =~ reservation.audiobook_id
    refute log =~ "stray"
    assert File.exists?(stray)
  end

  test "keeps the reservation and reports an uncertain acceptance when the outcome cannot be read",
       %{
         storage_root: storage_root
       } do
    reservation = reserve(storage_root)

    # the record cannot be written or read, so the outcome is unknown
    Repo.query!("ALTER TABLE audiobooks RENAME TO audiobooks_unreadable")

    assert {:error, error} =
             Library.accept_hls(
               %{title: "The Long Book", author: "A. Writer", playlist_url: @playlist_url},
               private_arguments: %{reservation: reservation, storage_root: storage_root}
             )

    assert %Ash.Error.Unknown{} = error

    # the reservation is kept, so the acceptance is never replayed blindly
    assert reservation?(storage_root, reservation)

    Repo.query!("ALTER TABLE audiobooks_unreadable RENAME TO audiobooks")
  end

  defp reservation?(storage_root, reservation) do
    storage_root |> Path.join(reservation.storage_directory) |> File.exists?()
  end

  # A real reservation: the owned directory of a book that does not exist
  # yet.
  defp reserve(storage_root) do
    assert {:ok, reservation} =
             Storage.reserve_audiobook(
               %{author: "A. Writer", title: "The Long Book"},
               root: storage_root
             )

    reservation
  end
end
