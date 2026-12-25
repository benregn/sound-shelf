defmodule SoundShelfWeb.AudiobookLive.ShowTest do
  @moduledoc """
  The live detail page of one audiobook.

  The page follows the import of the audiobook: it re-reads the audiobook
  and its execution status while the import runs, it stops when the
  audiobook is ready or failed, it offers the download of a ready audiobook
  and the retry of a failed one, and it keeps the artwork warning apart
  from the audio state.

  The audio error is the bounded message of the domain's execution status,
  so the page never shows a raw diagnostic. The artwork warning is a
  separate notice: it never calls the audio a failure, never hides the
  download of a ready audiobook and never offers a retry of the audio.
  """

  # The read-failure test alters the database schema and must run exclusively.
  use SoundShelfWeb.ConnCase, async: false

  import Ecto.Query
  import PhoenixTest
  import SoundShelf.Generator
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Library
  alias SoundShelf.Library.ImportProgress
  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.Delivery.Changes.EnqueueDelivery
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.ProviderStub
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelfWeb.AudiobookLive.Show

  # The warning the media module records for a practical unsupported
  # artwork case.
  @artwork_warning "attached artwork uses an unsupported image codec and was not preserved"

  # The bounded internal error of the import path.
  @internal_error "The import failed with an unexpected error."

  # The states the queue still owns.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  @append_playlist_id "hyR7v"
  @append_playlist_title "Bedtime Stories"
  @append_owner_user_id "auth0|owner-123"

  @journey_upload_id "ui-upload-123"
  @journey_signed_url "https://signed-upload.example.test/upload/#{@journey_upload_id}?X-Amz-Signature=ui-canary&x-id=PutObject"
  @journey_transcoded_hash "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
  @journey_card_id "AB12C"
  @library_snapshot_fields [:title, :author, :state, :master_path, :storage_directory]

  # PhoenixTest routes through the endpoint itself; ConnCase only hands it to
  # Phoenix.ConnTest dispatches.
  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  describe "the live import status" do
    test "shows the queued import of a processing audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Queued Book"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Queued")
      |> assert_has("#import-status", text: "The import is waiting for the worker to pick it up.")
      # the page follows the import and says so
      |> assert_has("#live-refresh-note", text: "This page updates when the import changes")
      # no stage and no progress is promised
      |> refute_has("#import-status", text: "%")
    end

    test "shows the same queue state at the web path of an extension-origin acceptance", %{
      conn: conn
    } do
      document = %{
        "data" => %{
          "type" => "audiobooks",
          "attributes" => %{
            "title" => "Extension Book",
            "author" => "A. Writer",
            "playlist_url" => "https://media.example.com/book/playlist.m3u8"
          }
        }
      }

      response =
        conn
        |> put_req_header("content-type", "application/vnd.api+json")
        |> put_req_header("accept", "application/vnd.api+json")
        |> put_req_header("x-sound-shelf-client", "extension")
        |> post(~p"/api/audiobooks", Jason.encode!(document))

      assert response.status == 201

      %{"data" => %{"attributes" => %{"web_path" => web_path}}} =
        Jason.decode!(response.resp_body)

      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit(web_path)
      |> assert_has("#import-status", text: "Queued")
      |> assert_has("#import-status", text: "The import is waiting for the worker to pick it up.")
    end

    test "shows the last recorded preparation stage of a running import", %{conn: conn} do
      book = generate(audiobook(title: "Preparing Book"))
      job = running_job(book.id)
      record_stage(book, job, :encoding)

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Working")
      |> assert_has("#import-status", text: "Last recorded stage: Preparing audio")
      |> assert_has("#import-milestones", text: "Done: Upload staged")
      |> assert_has("#import-milestones", text: "Done: Source checked and measured")
      |> assert_has("#import-progress-time")
      |> assert_has("#import-stage-note", text: "the work may already have advanced farther")
    end

    test "shows the last recorded verification stage of a running import", %{conn: conn} do
      book = generate(audiobook(title: "Verifying Book"))
      job = running_job(book.id)
      record_stage(book, job, :checking_candidate)

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Working")
      |> assert_has("#import-status", text: "Last recorded stage: Checking prepared audio")
      |> assert_has("#import-milestones", text: "Done: Audio prepared")
      |> refute_has("#import-status", text: "Checking prepared audio now")
    end

    test "shows the live audio position of the executing pass", %{conn: conn} do
      book = generate(audiobook(title: "Encoding Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 1_294_000_000, runner, worker)

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Encoding audio · Audio position 00:21:34")
      # no percentage and no remaining time joins the position
      |> refute_has("#import-status", text: "%")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "labels every pass with its operation", %{conn: conn} do
      for {pass, label} <- [
            {:measure_source, "Measuring source audio"},
            {:measure_verification_source, "Measuring source for verification"},
            {{:calibrate, 2}, "Calibrating loudness (pass 2)"},
            {:verify_candidate, "Checking prepared audio"},
            {:verify_published, "Checking published audio"}
          ] do
        book = generate(audiobook())
        job = executing_job(book.id)
        runner = owner()
        worker = owner()

        key = {book.id, job.id, job.attempt, job.attempted_at}
        ImportProgress.advance(key, pass, 3_600_000_000, runner, worker)

        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "#{label} · Audio position 01:00:00")

        stop_owner(runner)
        stop_owner(worker)
      end
    end

    test "follows the advancing position on its periodic checks", %{conn: conn} do
      book = generate(audiobook(title: "Advancing Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :measure_source, 5_000_000, runner, worker)

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "Audio position 00:00:05")

      ImportProgress.advance(key, :measure_source, 12_000_000, runner, worker)

      assert_has(session, "#import-status", text: "Audio position 00:00:12", timeout: 3_500)

      stop_owner(runner)
      stop_owner(worker)
    end

    test "a cleared pass stops showing its position", %{conn: conn} do
      book = generate(audiobook(title: "Clearing Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "Audio position 00:00:05")

      ImportProgress.clear(key, runner)

      refute_has(session, "#import-status", text: "Audio position", timeout: 3_500)

      stop_owner(runner)
      stop_owner(worker)
    end

    test "a second visit during the same live pass gets the current position", %{conn: conn} do
      book = generate(audiobook(title: "Second Visit Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "Audio position 00:00:05")

      ImportProgress.advance(key, :encode, 12_000_000, runner, worker)
      assert_has(session, "#import-status", text: "Audio position 00:00:12", timeout: 3_500)

      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Audio position 00:00:12")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "a new attempt starts blank and then shows its own lower position", %{conn: conn} do
      book = generate(audiobook(title: "Second Attempt Book"))
      first_job = executing_job(book.id, 1)
      first_runner = owner()
      first_worker = owner()

      first_key = {book.id, first_job.id, first_job.attempt, first_job.attempted_at}
      ImportProgress.advance(first_key, :encode, 12_000_000, first_runner, first_worker)

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "Encoding audio · Audio position 00:00:12")

      second_job = executing_job(book.id, 2)

      refute_has(session, "#import-ffmpeg-progress", timeout: 3_500)

      second_runner = owner()
      second_worker = owner()
      second_key = {book.id, second_job.id, second_job.attempt, second_job.attempted_at}
      ImportProgress.advance(second_key, :encode, 4_000_000, second_runner, second_worker)

      assert_has(session, "#import-status",
        text: "Encoding audio · Audio position 00:00:04",
        timeout: 3_500
      )

      refute_has(session, "#import-status", text: "Audio position 00:00:12")

      stop_owner(first_runner)
      stop_owner(first_worker)
      stop_owner(second_runner)
      stop_owner(second_worker)
    end

    test "failure and ready never show a lingering position", %{conn: conn} do
      for finish <- [:failed, :ready] do
        book = generate(audiobook(title: "Settling #{finish}"))
        job = executing_job(book.id)
        runner = owner()
        worker = owner()

        key = {book.id, job.id, job.attempt, job.attempted_at}
        ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

        session =
          conn
          |> visit("/audiobooks/#{book.id}")
          |> assert_has("#import-status", text: "Audio position 00:00:05")

        case finish do
          :failed ->
            assert {:ok, _failed} =
                     Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

            assert_has(session, "#import-status", text: "Failed", timeout: 3_500)

          :ready ->
            assert {:ok, _ready} =
                     Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

            assert_has(session, "#import-status", text: "Ready", timeout: 3_500)
        end

        refute_has(session, "#import-ffmpeg-progress")

        stop_owner(runner)
        stop_owner(worker)
      end
    end

    test "a status-read error never shows a lingering position", %{conn: conn} do
      book = generate(audiobook(title: "Unreadable Position Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status", text: "Audio position 00:00:05")

      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

      assert_has(session, "#import-status", text: "Status unavailable", timeout: 3_500)
      refute_has(session, "#import-ffmpeg-progress")

      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error_unreadable TO last_error")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "a waiting retry shows no position of the finished attempt", %{conn: conn} do
      book = generate(audiobook(title: "Retry Position Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      job_state(book.id, "retryable")

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Waiting to retry")
      |> refute_has("#import-ffmpeg-progress")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "another book never shows the position of this one", %{conn: conn} do
      book = generate(audiobook(title: "Positioned Book"))
      other = generate(audiobook(title: "Other Book"))
      job = executing_job(book.id)
      executing_job(other.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      conn
      |> visit("/audiobooks/#{other.id}")
      |> refute_has("#import-ffmpeg-progress")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "no diagnostic, path or command text reaches the page", %{conn: conn} do
      book = generate(audiobook(title: "Canary Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#import-ffmpeg-progress", text: "Encoding audio · Audio position 00:00:05")

      for canary <- [
            "out_time_us",
            "out_time_ms",
            "pipe:2",
            "-progress",
            "stats_period",
            "bitrate=",
            "speed=",
            "dup_frames",
            "/tmp",
            "ffmpeg"
          ] do
        refute_has(session, "#import-ffmpeg-progress", text: canary)
      end

      stop_owner(runner)
      stop_owner(worker)
    end

    test "a queued import shows no position even when one was observed", %{conn: conn} do
      book = generate(audiobook(title: "Queued Position Book"))
      job = executing_job(book.id)
      runner = owner()
      worker = owner()

      key = {book.id, job.id, job.attempt, job.attempted_at}
      ImportProgress.advance(key, :encode, 5_000_000, runner, worker)

      # the job is not executing any more: the queue owns it in its
      # available state and the position is nothing the page may show
      job_state(book.id, "available")

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Queued")
      |> refute_has("#import-status", text: "Audio position")

      stop_owner(runner)
      stop_owner(worker)
    end

    test "never reports an acquisition stage for an upload", %{conn: conn} do
      book = generate(audiobook(title: "Acquiring Book"))
      running_job(book.id)

      assert {:ok, _updated} =
               Library.record_activity(book, %{}, private_arguments: %{activity: :acquiring})

      session = visit(conn, "/audiobooks/#{book.id}")

      # the import runs, but an upload never reports a stage it does not have
      assert_has(session, "#import-status", text: "Working")
      refute_has(session, "#import-status", text: "Acquiring")
    end

    test "shows a waiting retry", %{conn: conn} do
      book = generate(audiobook(title: "Retrying Book"))
      waiting_job(book.id)

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Waiting to retry")
      |> assert_has("#import-status", text: "The import will try again on its own.")
    end

    test "shows the last recorded stage before retry without active wording", %{conn: conn} do
      book = generate(audiobook(title: "Retry History Book"))
      job = waiting_job(book.id)
      record_stage(book, job, :checking_candidate)

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Waiting to retry")
      |> assert_has("#import-status",
        text: "Last recorded stage before retry: Checking prepared audio"
      )
      |> assert_has("#import-milestones", text: "Done: Audio prepared")
      |> refute_has("#import-status", text: "Working")
      # no work advances while the retry waits, so no running-work note
      |> refute_has("#import-stage-note")
    end

    test "hides the prior attempt's stage as soon as the next attempt is claimed", %{conn: conn} do
      book = generate(audiobook(title: "Next Attempt Book"))
      job = running_job(book.id)
      record_stage(book, job, :encoding)
      next_attempted_at = DateTime.add(job.attempted_at, 5, :second)

      Oban.Job
      |> where([row], row.id == ^job.id)
      |> Repo.update_all(set: [attempt: 2, attempted_at: next_attempted_at])

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Working")
      |> assert_has("#import-status", text: "Import started")
      |> refute_has("#import-status", text: "Last recorded stage")
      |> refute_has("#import-milestones")
    end

    test "keeps a valid stage as history when no import is running", %{conn: conn} do
      book = generate(audiobook(title: "Historical Book"))
      job = running_job(book.id)
      record_stage(book, job, :checking_existing)
      job_state(book.id, "suspended")

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Needs attention")
      |> assert_has("#import-status", text: "No import is running.")
      |> assert_has("#import-status", text: "Last recorded stage: Checking an existing master")
      |> assert_has("#import-milestones", text: "Done: Existing master found")
      |> refute_has("#import-milestones", text: "Done: Audio prepared")
      # nothing runs and nothing advances, so the history is not a running note
      |> refute_has("#import-stage-note")
    end

    test "keeps a valid stage as history when the job is pruned", %{conn: conn} do
      book = generate(audiobook(title: "Pruned History Book"))
      job = running_job(book.id)
      observed = record_stage(book, job, :checking_candidate)

      Oban.Job
      |> where([row], row.id == ^job.id)
      |> Repo.delete_all()

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status", text: "Needs attention")
      |> assert_has("#import-status", text: "No import is running.")
      |> assert_has("#import-status", text: "Last recorded stage: Checking prepared audio")
      |> assert_has("#import-progress-time[datetime='#{observed.import_stage["reached_at"]}']")
      |> assert_has("#import-milestones", text: "Done: Audio prepared")
      |> refute_has("#import-stage-note")
    end

    test "keeps the same observation time across polls and remounts", %{conn: conn} do
      book = generate(audiobook(title: "Stable Time Book"))
      job = book.id |> running_job() |> with_distinctive_identity()
      observed = record_stage(book, job, :checking_candidate)
      timestamp = observed.import_stage["reached_at"]

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-progress-time[datetime='#{timestamp}']")

      # the page renders no attempt identity or technical diagnostics
      refute_has(session, "#import-status", text: Integer.to_string(job.id))
      refute_has(session, "#import-status", text: DateTime.to_iso8601(job.attempted_at))

      socket = live_socket(session)
      token = socket.assigns[:poll_timer].token
      send(session.view.pid, {:poll, token})

      session
      |> assert_has("#import-progress-time[datetime='#{timestamp}']", timeout: 1_000)
      |> reload_page()
      |> assert_has("#import-progress-time[datetime='#{timestamp}']")
      |> assert_has("#import-status", text: "Last recorded stage: Checking prepared audio")
    end

    test "shows a stale activity without a job as an import that needs attention", %{conn: conn} do
      book = generate(audiobook(title: "Stale Book"))

      # the job of the first attempt is over and its activity is still
      # recorded
      finish_old_job(book.id)

      assert {:ok, _updated} =
               Library.record_activity(book, %{}, private_arguments: %{activity: :verifying})

      session = visit(conn, "/audiobooks/#{book.id}")

      # no worker runs, so no stage is reported
      assert_has(session, "#import-status", text: "Needs attention")
      assert_has(session, "#import-status", text: "No import is running.")
      refute_has(session, "#import-status", text: "Verifying")
      refute_has(session, "#import-status", text: "Queued")
    end

    test "follows a finished import to ready and offers the download", %{conn: conn} do
      book = generate(audiobook(title: "Finishing Book"))
      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#import-status", text: "Queued")

      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

      # the connected page follows the import on its own
      assert_has(session, "#import-status", text: "Ready", timeout: 5_000)
      assert_has(session, "a#download-link[href='/audiobooks/#{book.id}/download']")
      # a finished import is not followed any more
      refute_has(session, "#live-refresh-note")
      # and a ready audiobook is never retried
      refute_has(session, "#retry-button")
      # the private file references never reach the page
      refute_has(session, "main", text: book.storage_directory)
      refute_has(session, "main", text: "master.m4a")
      refute_has(session, "main", text: "upload")
      refute_has(session, "button", text: "Retry")
    end

    test "follows a failed import and offers the retry", %{conn: conn} do
      book = generate(audiobook(title: "Failing Book"))
      session = visit(conn, "/audiobooks/#{book.id}")

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the connected page follows the import on its own
      assert_has(session, "#import-status", text: "Failed", timeout: 5_000)
      assert_has(session, "#audio-error", text: "The import ran out of time.")
      assert_has(session, "button#retry-button", text: "Retry the import")
      # a failed import has no download
      refute_has(session, "#download-link")
      # and it is not followed any more
      refute_has(session, "#live-refresh-note")
    end

    test "rebuilds the page from the backend when it is opened again", %{conn: conn} do
      book = generate(audiobook(title: "Reopened Book"))

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      session = visit(conn, "/audiobooks/#{book.id}")

      # the page shows the state of the backend, not a remembered state
      assert_has(session, "#import-status", text: "Failed")
      refute_has(session, "#import-status", text: "Queued")
    end
  end

  describe "the retry of a failed import" do
    test "a failed audiobook can be retried from the page", %{conn: conn} do
      book = generate(audiobook(title: "Retryable Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is over, so a deliberate retry can
      # start a fresh import
      finish_old_job(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      assert_has(session, "button#retry-button", text: "Retry the import")

      session = click_button(session, "Retry the import")

      # the retry moved the audiobook back to processing and started one
      # import
      assert Library.get_audiobook!(failed.id).state == :processing
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)

      # the page shows the new state and offers no second retry
      assert_has(session, "#import-status", text: "Queued")
      refute_has(session, "#retry-button")
    end

    test "an active import refuses the retry and the conflict is reported", %{conn: conn} do
      book = generate(audiobook(title: "Conflicting Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is still active
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      session = click_button(session, "Retry the import")

      # the conflict is reported with fixed text
      assert_has(session, "#retry-message", text: "An import for this audiobook is already active")

      # the pending state was reset: the retry is offered again and is not
      # disabled
      refute_has(session, "button#retry-button[disabled]")

      # the audiobook stays failed and no second import was started
      assert Library.get_audiobook!(failed.id).state == :failed
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)
    end

    test "a second activation starts no second import", %{conn: conn} do
      book = generate(audiobook(title: "Twice Retried Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is still active, so the retry is refused
      # and the page keeps offering it
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      session = click_button(session, "Retry the import")
      session = click_button(session, "Retry the import")

      # the second activation started no second import
      assert Library.get_audiobook!(failed.id).state == :failed
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)

      # and the page reports the conflict
      assert_has(session, "#retry-message", text: "An import for this audiobook is already active")
    end

    test "a second client that retries a running import is refused", %{conn: conn} do
      book = generate(audiobook(title: "Concurrent Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      finish_old_job(failed.id)

      first = visit(conn, "/audiobooks/#{failed.id}")

      second =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{failed.id}")

      # the socket of the second client as it was before the first client
      # started the import: it still holds the failed record
      stale = live_socket(second)

      # the first client starts the import
      first = click_button(first, "Retry the import")
      assert_has(first, "#import-status", text: "Queued")
      assert Library.get_audiobook!(failed.id).state == :processing

      # the second client follows the announcement of the started import:
      # it shows the truth of the audiobook and offers no second retry
      assert_has(second, "#import-status", text: "Queued", timeout: 2_000)
      refute_has(second, "#retry-button")

      # a client that still holds the failed record is refused by the
      # domain, and the page reports the conflict and reloads the truth
      {:noreply, pending} = Show.handle_event("retry", %{}, stale)
      assert_receive :retry
      {:noreply, refused} = Show.handle_info(:retry, pending)

      assert_has(page_of(conn, refused), "#import-status", text: "Queued")

      assert_has(page_of(conn, refused), "#retry-message", text: "An import is already running for this audiobook.")

      # only one import was started
      assert [%Oban.Job{state: "available"}] = active_jobs(failed.id)
    end

    test "a pending retry disables the button and a second activation starts no import", %{
      conn: conn
    } do
      book = generate(audiobook(title: "Pending Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is over, so the retry would start an
      # import
      finish_old_job(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      socket = live_socket(session)

      # the first activation marks the retry as pending and dispatches it
      # exactly once
      {:noreply, pending} = Show.handle_event("retry", %{}, socket)
      assert pending.assigns.retrying
      assert_receive :retry

      # the button is disabled while the retry is pending
      page = page_of(conn, pending)
      assert_has(page, "button#retry-button", text: "Retry the import")
      assert_has(page, "button#retry-button[disabled]")

      # a second activation while the retry is pending neither dispatches
      # again nor starts an import
      {:noreply, again} = Show.handle_event("retry", %{}, pending)
      assert again.assigns.retrying
      refute_receive :retry

      assert Library.get_audiobook!(failed.id).state == :failed
      assert Repo.aggregate(Oban.Job, :count) == 1
    end
  end

  describe "the live polling" do
    test "a rejected activation never starts a second poll chain", %{conn: conn} do
      book = generate(audiobook(title: "Polled Book"))
      session = visit(conn, "/audiobooks/#{book.id}")
      timer = live_socket(session).assigns[:poll_timer]
      assert timer

      # Exercise the running view, not copies of its socket. Each rejected
      # activation must leave the original pending timer intact.
      unwrap(session, &Phoenix.LiveViewTest.render_hook(&1, "retry", %{}))
      assert live_socket(session).assigns[:poll_timer] == timer
      unwrap(session, &Phoenix.LiveViewTest.render_hook(&1, "retry", %{}))
      assert live_socket(session).assigns[:poll_timer] == timer
    end

    test "a finished import stops the polling", %{conn: conn} do
      book = generate(audiobook(title: "Settling Book"))
      session = visit(conn, "/audiobooks/#{book.id}")
      timer = live_socket(session).assigns[:poll_timer]
      assert timer

      # The mounted view reconciles the finished record and stops polling.
      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

      send(session.view.pid, {:poll, timer.token})
      assert_has(session, "#download-link")
      settled = live_socket(session)
      assert settled.assigns[:poll_timer] == nil
      assert settled.assigns.audiobook.state == :ready
    end

    test "a failed read shows that the status is unavailable and a later read recovers", %{
      conn: conn
    } do
      book = generate(audiobook(title: "Unreadable Book"))
      session = visit(conn, "/audiobooks/#{book.id}")
      socket = live_socket(session)

      # the read fails inside this sandbox transaction
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

      {:noreply, failed} = Show.handle_info({:poll, socket.assigns[:poll_timer].token}, socket)

      # the page does not claim its last known status as the current one and
      # does not claim that the import stopped
      assert failed.assigns.status_unavailable
      page = page_of(conn, failed)
      assert_has(page, "#import-status", text: "Status unavailable")
      assert_has(page, "#import-status", text: "The import status could not be read just now.")
      refute_has(page, "#import-status", text: "Queued")
      refute_has(page, "#import-status", text: "not running")

      # the read recovers
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error_unreadable TO last_error")

      {:noreply, recovered} = Show.handle_info({:poll, failed.assigns[:poll_timer].token}, failed)

      refute recovered.assigns.status_unavailable
      assert_has(page_of(conn, recovered), "#import-status", text: "Queued")
    end

    test "a successful retry that loses its follow-up read keeps the processing record", %{
      conn: conn
    } do
      book = generate(audiobook(title: "Retry Then Read"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is over, so the retry starts an import
      finish_old_job(failed.id)

      # The controlled transaction fault: the job of the retry removes the
      # audiobook, so the follow-up read of the page finds nothing. The
      # rule and the backup live in this test's transaction.
      backup_audiobook(failed.id)
      remove_audiobook_after_job()

      session = visit(conn, "/audiobooks/#{failed.id}")
      socket = live_socket(session)

      # the real callbacks of the page run the retry
      {:noreply, pending} = Show.handle_event("retry", %{}, socket)
      assert_receive :retry
      {:noreply, retried} = Show.handle_info(:retry, pending)

      # the record the domain returned is authoritative: the page knows that
      # the import runs, although the follow-up read failed
      assert retried.assigns.audiobook.state == :processing
      assert retried.assigns.status_unavailable

      # and exactly one recovery poll is pending
      assert retried.assigns[:poll_timer]

      # the page promises the re-read it really makes and claims no missing
      # diagnostic
      page = page_of(conn, retried)
      assert_has(page, "#import-status", text: "This page keeps trying.")
      refute_has(page, "main", text: "No diagnostic was recorded")

      # the read recovers
      restore_audiobook(failed.id)

      {:noreply, recovered} =
        Show.handle_info({:poll, retried.assigns[:poll_timer].token}, retried)

      refute recovered.assigns.status_unavailable
      assert recovered.assigns.audiobook.state == :processing
      assert_has(page_of(conn, recovered), "#import-status", text: "Queued")
    end

    test "a failed record whose status cannot be read shows the reload guidance", %{conn: conn} do
      book = generate(audiobook(title: "Unreadable Status"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      session = visit(conn, "/audiobooks/#{failed.id}")
      assert_has(session, "#import-status p.font-medium", text: "Failed", exact: true)

      # the reads of the page fail from now on
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

      # the retry reads the backend again and cannot read it
      session = click_button(session, "Retry the import")

      assert_has(session, "#import-status", text: "Status unavailable")

      # a record that is not polled must not promise a re-read
      assert_has(session, "#import-status", text: "Reload the page to try again.")
      refute_has(session, "#import-status", text: "This page keeps trying.")
      refute_has(session, "#import-status", text: "not running")

      # an unknown status is not a missing diagnostic
      refute_has(session, "main", text: "No diagnostic was recorded")
    end
  end

  describe "the library announcements" do
    test "the page listens to the topic of its own audiobook only", %{conn: conn} do
      book = generate(audiobook(title: "Listened Book"))
      other = generate(audiobook(title: "Other Book"))

      session = visit(conn, "/audiobooks/#{book.id}")

      # the connected page is subscribed to the topic of its own audiobook
      assert [{pid, _meta}] =
               Registry.lookup(SoundShelf.PubSub, Library.audiobook_topic!(book.id))

      assert pid == session.view.pid

      # and to no other audiobook's topic
      assert [] = Registry.lookup(SoundShelf.PubSub, Library.audiobook_topic!(other.id))
    end

    test "a terminal failed page follows another client's retry through the announcement", %{
      conn: conn
    } do
      book = generate(audiobook(title: "Notified Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is over, so a deliberate retry can
      # start a fresh import
      finish_old_job(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      assert_has(session, "#import-status p.font-medium", text: "Failed", exact: true)

      # a terminal page does not poll, so only an announcement can move it
      socket = live_socket(session)
      refute socket.assigns[:poll_timer]

      # another client retries the audiobook
      other =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{failed.id}")

      other = click_button(other, "Retry the import")
      assert_has(other, "#import-status", text: "Queued")

      # the first page follows the change of the audiobook
      assert_has(session, "#import-status", text: "Queued", timeout: 2_000)
      refute_has(session, "#retry-button")
    end

    test "a running page follows a recorded stage through the announcement", %{conn: conn} do
      book = generate(audiobook(title: "Staged Book"))
      job = running_job(book.id)

      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#import-status", text: "Working")

      # the waiting timer is cancelled, so only the announcement can move
      # the page
      cancel_waiting_timer(session)

      # the worker records the milestone it observed
      record_stage(book, job, :encoding)

      assert_has(session, "#import-status",
        text: "Last recorded stage: Preparing audio",
        timeout: 2_000
      )
    end

    test "a running page follows a finished import through the announcement", %{conn: conn} do
      book = generate(audiobook(title: "Finished Book"))

      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#import-status", text: "Queued")

      # the waiting timer is cancelled, so only the announcement can move
      # the page
      cancel_waiting_timer(session)

      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

      assert_has(session, "#import-status", text: "Ready", timeout: 2_000)
      assert_has(session, "a#download-link[href='/audiobooks/#{book.id}/download']")
    end

    test "a page follows an artwork warning through the announcement", %{conn: conn} do
      book = generate(audiobook(title: "Artwork Book"))

      session = visit(conn, "/audiobooks/#{book.id}")
      cancel_waiting_timer(session)

      assert {:ok, _warned} =
               Library.record_artwork_warning(book, %{}, private_arguments: %{cover_error: @artwork_warning})

      # the artwork warning is apart from the audio state: it never calls
      # the audio a failure and never offers a retry of the audio
      assert_has(session, "#artwork-warning", text: "Artwork warning")
      refute_has(session, "#audio-error")
      refute_has(session, "#retry-button")
    end

    test "an announcement keeps the one pending poll chain", %{conn: conn} do
      book = generate(audiobook(title: "Single Chain Book"))
      job = running_job(book.id)

      session = visit(conn, "/audiobooks/#{book.id}")
      socket = live_socket(session)
      token = socket.assigns[:poll_timer].token

      # the waiting timer is cancelled, so the pending chain can only be
      # replaced by a second one
      cancel_waiting_timer(session)

      record_stage(book, job, :encoding)

      assert_has(session, "#import-status",
        text: "Last recorded stage: Preparing audio",
        timeout: 2_000
      )

      # the pending poll is the same one: the announcement started no
      # second chain
      assert live_socket(session).assigns[:poll_timer].token == token
    end

    test "an announcement of another audiobook is ignored", %{conn: conn} do
      book = generate(audiobook(title: "My Book"))
      other = generate(audiobook(title: "Other Book"))

      session = visit(conn, "/audiobooks/#{book.id}")
      socket = live_socket(session)

      announcement = %Phoenix.Socket.Broadcast{
        topic: Library.audiobook_topic!(other.id),
        event: "mark_ready",
        payload: %{audiobook_id: other.id}
      }

      {:noreply, unchanged} = Show.handle_info(announcement, socket)

      # a message about another audiobook is ignored, even if it is sent
      # on this page's topic
      announcement = %{
        announcement
        | topic: Library.audiobook_topic!(book.id)
      }

      {:noreply, still_unchanged} = Show.handle_info(announcement, unchanged)

      # the page keeps its own audiobook and its own pending poll
      assert still_unchanged.assigns.audiobook.id == book.id
      assert still_unchanged.assigns[:poll_timer] == socket.assigns[:poll_timer]
    end

    test "a read that fails after an announcement arms a bounded recovery", %{conn: conn} do
      book = generate(audiobook(title: "Unreadable Notified Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      # the job of the first attempt is over, so a deliberate retry can
      # start a fresh import
      finish_old_job(failed.id)

      session = visit(conn, "/audiobooks/#{failed.id}")
      assert_has(session, "#import-status p.font-medium", text: "Failed", exact: true)

      # The controlled transaction fault: the job of the retry removes the
      # audiobook, so the read of the page finds nothing. The rule and the
      # backup live in this test's transaction.
      backup_audiobook(failed.id)
      remove_audiobook_after_job()

      # another client retries the audiobook
      other =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{failed.id}")

      click_button(other, "Retry the import")

      # the announcement of the retry reaches the page, but the page
      # cannot read the audiobook
      assert_has(session, "#import-status", text: "Status unavailable", timeout: 2_000)

      socket = live_socket(session)

      # the terminal page arms a recovery: the backend may have started a
      # new import that the failed read could not see
      assert socket.assigns.status_unavailable
      assert socket.assigns[:poll_timer]

      # and the page promises the re-read it really makes
      assert_has(session, "#import-status", text: "This page keeps trying.")

      # the read recovers on the pending timer, without another event or
      # an explicit request from the test
      restore_audiobook(failed.id)

      assert_has(session, "#import-status", text: "Queued", timeout: 3_000)

      recovered = live_socket(session)
      refute recovered.assigns.status_unavailable
      assert recovered.assigns.audiobook.state == :processing
      assert recovered.assigns[:poll_timer]
    end

    test "failed reads of a terminal record have a bounded recovery and keep the subscription", %{
      conn: conn
    } do
      book = generate(audiobook(title: "Bounded Recovery Book"))

      assert {:ok, failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      session = visit(conn, "/audiobooks/#{failed.id}")
      socket = live_socket(session)
      refute socket.assigns[:poll_timer]

      # the reads of the page fail from now on
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

      # the change announces, but its read fails; the terminal record arms
      # one bounded recovery chain
      failed.id
      |> Library.audiobook_topic!()
      |> SoundShelfWeb.Endpoint.broadcast("record_activity", %{audiobook_id: failed.id})

      assert_has(session, "#import-status", text: "Status unavailable", timeout: 1_000)
      first = live_socket(session)
      assert first.assigns[:poll_timer]
      assert first.assigns.recovery_reads == 3

      # every failed reconciliation spends one read from the same chain
      {:noreply, second} = Show.handle_info({:poll, first.assigns[:poll_timer].token}, first)
      assert second.assigns.recovery_reads == 2
      assert second.assigns[:poll_timer]

      {:noreply, third} = Show.handle_info({:poll, second.assigns[:poll_timer].token}, second)
      assert third.assigns.recovery_reads == 1
      assert third.assigns[:poll_timer]

      {:noreply, exhausted} = Show.handle_info({:poll, third.assigns[:poll_timer].token}, third)
      assert exhausted.assigns.recovery_reads == 0
      refute exhausted.assigns[:poll_timer]

      # after the read recovers, the page still has its subscription and
      # reads the terminal truth from the next notification
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error_unreadable TO last_error")

      failed.id
      |> Library.audiobook_topic!()
      |> SoundShelfWeb.Endpoint.broadcast("record_activity", %{audiobook_id: failed.id})

      assert_has(session, "#import-status p.font-medium",
        text: "Failed",
        exact: true,
        timeout: 1_000
      )

      refute live_socket(session).assigns.status_unavailable
      refute live_socket(session).assigns[:poll_timer]
    end

    test "a change that announces nothing is reconciled by the waiting poll", %{conn: conn} do
      book = generate(audiobook(title: "Quiet Book"))

      session = visit(conn, "/audiobooks/#{book.id}")
      socket = live_socket(session)

      # the record changes without an announcement: the state is written
      # directly, so nothing reaches the page
      Repo.query!("UPDATE audiobooks SET state = 'failed', last_error = $2 WHERE id = $1", [
        Ecto.UUID.dump!(book.id),
        "The import ran out of time."
      ])

      # the waiting poll reconciles the change that was not announced
      {:noreply, settled} = Show.handle_info({:poll, socket.assigns[:poll_timer].token}, socket)

      assert settled.assigns.audiobook.state == :failed
      assert settled.assigns[:poll_timer] == nil
    end
  end

  describe "the artwork warning" do
    test "is shown apart from the audio state of a processing audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Covered Book"))

      assert {:ok, _warned} =
               Library.record_artwork_warning(book, %{}, private_arguments: %{cover_error: @artwork_warning})

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#artwork-warning", text: "Artwork warning")

      assert_has(session, "#artwork-warning", text: "Some artwork could not be applied or preserved.")

      # the audio is not called a failure and no audio retry is offered
      refute_has(session, "#audio-error")
      refute_has(session, "#retry-button")
    end

    test "never hides the download of a ready audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Covered Ready Book"))

      assert {:ok, _warned} =
               Library.record_artwork_warning(book, %{}, private_arguments: %{cover_error: @artwork_warning})

      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#artwork-warning", text: "Artwork warning")
      assert_has(session, "#import-status", text: "Ready")
      assert_has(session, "a#download-link[href='/audiobooks/#{book.id}/download']")

      # the warning is not an audio failure and offers no audio retry
      refute_has(session, "#audio-error")
      refute_has(session, "#retry-button")
    end

    test "a ready item with a saved supplied cover and warning stays available", %{conn: conn} do
      book = generate(audiobook(cover_image_url: "https://covers.example.invalid/private.jpg"))
      cover_path = book.storage_directory <> "/cover.jpg"

      assert {:ok, _cover} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{
                   cover_path: cover_path,
                   cover_error: "supplied cover could not be embedded; existing artwork was retained"
                 }
               )

      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path(book)})

      session = visit(conn, "/audiobooks/#{book.id}")

      # the saved cover renders through the same-origin cover route
      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']")

      assert_has(session, "#artwork-warning", text: "Some artwork could not be applied or preserved.")

      assert_has(session, "#import-status", text: "Ready")
      assert_has(session, "a#download-link[href='/audiobooks/#{book.id}/download']")
      refute_has(session, "#retry-button")
      refute_has(session, "main", text: cover_path)
      refute_has(session, "main", text: "covers.example.invalid")
    end

    test "never echoes the recorded warning into the page", %{conn: conn} do
      book = generate(audiobook(title: "Covered Book"))

      assert {:ok, _warned} =
               Library.record_artwork_warning(book, %{}, private_arguments: %{cover_error: @artwork_warning})

      session = visit(conn, "/audiobooks/#{book.id}")

      # the warning is a fixed notice, the recorded text never reaches the
      # page
      refute_has(session, "#artwork-warning", text: "unsupported image codec")
      assert_has(session, "#artwork-warning", text: "Artwork warning")
    end
  end

  describe "the saved cover" do
    test "renders the same-origin cover image with descriptive alt text", %{conn: conn} do
      book = generate(audiobook(title: "The Long Book", author: "A. Writer"))
      cover_path = book.storage_directory <> "/cover.jpg"

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{}, private_arguments: %{cover_path: cover_path})

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']")
      assert_has(session, "img#audiobook-cover-image[alt='Cover of The Long Book by A. Writer']")

      # the stored reference and the remote URL never reach the page
      refute_has(session, "main", text: cover_path)
      refute_has(session, "main", text: "cover.jpg")
      refute_has(session, "img[src*='http']")
    end

    test "shows the cover of a processing audiobook while it still processes", %{conn: conn} do
      book = generate(audiobook(title: "Processing Cover Book"))

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{cover_path: book.storage_directory <> "/cover.png"}
               )

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#import-status", text: "Queued")
      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']")
      refute_has(session, "#audiobook-cover-empty")
    end

    test "shows the cover of a failed audiobook beside its retry", %{conn: conn} do
      book = generate(audiobook(title: "Failed Cover Book"))

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{cover_path: book.storage_directory <> "/cover.jpg"}
               )

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']")
      assert_has(session, "button#retry-button", text: "Retry the import")
      refute_has(session, "#download-link")
    end

    test "bounds the image without cropping or overflow", %{conn: conn} do
      book = generate(audiobook())

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{cover_path: book.storage_directory <> "/cover.jpg"}
               )

      session = visit(conn, "/audiobooks/#{book.id}")

      # the image is bounded in both directions and keeps its aspect ratio
      assert_has(session, "img#audiobook-cover-image.max-w-full.max-h-64.object-contain")
    end

    test "keeps a hidden accessible fallback for a failed image request", %{conn: conn} do
      book = generate(audiobook())

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{cover_path: book.storage_directory <> "/cover.jpg"}
               )

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#audiobook-cover-frame[phx-hook='CoverImage']")
      assert_has(session, "#audiobook-cover-fallback[hidden]", text: "could not be loaded")
    end

    test "an audiobook without a cover gets a neutral presentation", %{conn: conn} do
      book = generate(audiobook(title: "Bare Book"))

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#audiobook-cover-empty", text: "No cover image is saved for this audiobook.")

      refute_has(session, "img#audiobook-cover-image")
      refute_has(session, "#audiobook-cover-fallback")
    end

    test "an artwork warning without a saved cover stays the neutral presentation", %{conn: conn} do
      book = generate(audiobook(title: "Warned Bare Book"))

      assert {:ok, _warned} =
               Library.record_artwork_warning(book, %{}, private_arguments: %{cover_error: @artwork_warning})

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "#audiobook-cover-empty", text: "No cover image is saved for this audiobook.")

      assert_has(session, "#artwork-warning", text: "Artwork warning")
      refute_has(session, "img#audiobook-cover-image")
    end

    test "a cover saved during an open import appears through the announcement", %{conn: conn} do
      book = generate(audiobook(title: "Late Cover Book"))

      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#audiobook-cover-empty")
      refute_has(session, "img#audiobook-cover-image")

      # the waiting timer is cancelled, so only the announcement can move
      # the page
      cancel_waiting_timer(session)

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{cover_path: book.storage_directory <> "/cover.jpg"}
               )

      # the connected page re-reads the record and the cover shows itself
      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']", timeout: 2_000)

      refute_has(session, "#audiobook-cover-empty")
      assert_has(session, "#import-status", text: "Queued")
    end

    test "a saved cover never echoes the recorded warning or a raw reference", %{conn: conn} do
      book = generate(audiobook(title: "Referencing Cover Book"))
      cover_path = book.storage_directory <> "/cover.jpg"

      assert {:ok, _covered} =
               Library.record_cover_result(book, %{},
                 private_arguments: %{
                   cover_path: cover_path,
                   cover_error: "supplied cover could not be embedded; existing artwork was retained"
                 }
               )

      session = visit(conn, "/audiobooks/#{book.id}")

      assert_has(session, "img#audiobook-cover-image[src='/audiobooks/#{book.id}/cover']")
      refute_has(session, "main", text: book.storage_directory)
      refute_has(session, "main", text: "cover.jpg")
    end
  end

  describe "the saved audiobook detail" do
    test "shows the title, author and the live status", %{conn: conn} do
      book = generate(audiobook(title: "The Long Book", author: "A. Writer"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("h1", text: "The Long Book")
      |> assert_has("main", text: "A. Writer")
      |> assert_has("main", text: "live status of this audiobook's import")
      |> assert_has("#import-status", text: "Queued")
    end

    test "shows series and the source-details URL as plain text", %{conn: conn} do
      book =
        generate(
          audiobook(
            series: "The Series",
            source_url: "https://example.com/books/the-long-book?a=1&b=2"
          )
        )

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("dd", text: "The Series")
        |> assert_has("dd", text: "https://example.com/books/the-long-book?a=1&b=2")

      refute_has(session, "a[href*='example.com/books']")
      refute_has(session, "a", text: "the-long-book")
    end

    test "omits series and source details when they are absent", %{conn: conn} do
      book = generate(audiobook(series: nil, source_url: nil))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("h1", text: "The Long Book")
      |> refute_has("dt", text: "Series")
      |> refute_has("dt", text: "Source")
    end

    test "escapes markup-looking metadata instead of injecting it", %{conn: conn} do
      book =
        generate(
          audiobook(
            title: ~s|<em data-injected="yes">hook</em>|,
            source_url: ~s|https://example.com/"><em data-injected="yes"></em>|
          )
        )

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("h1", text: ~s|<em data-injected="yes">hook</em>|)

      refute_has(session, "[data-injected]")
    end

    test "wraps long titles, authors and source details", %{conn: conn} do
      long = String.duplicate("long-", 80)
      book = generate(audiobook(title: long, author: long, source_url: "https://x/#{long}"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("h1.break-words", text: long)
      |> assert_has("dd.break-words", text: long, count: 2)
    end

    test "links back to the library list", %{conn: conn} do
      book = generate(audiobook(title: "Waypoint Book"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> click_link("Back to library")
      |> assert_path("/audiobooks")
      |> assert_has(".cinder-list h2", text: "Waypoint Book")
    end

    test "never offers a form to edit the metadata of an accepted audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Unedited Book"))

      session = visit(conn, "/audiobooks/#{book.id}")

      refute_has(session, "form")
      refute_has(session, "input")
    end
  end

  describe "the audio error" do
    test "maps the recognized error to the bounded message of the domain", %{conn: conn} do
      book = generate(audiobook(title: "Failed Book"))

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status p.font-medium", text: "Failed", exact: true)
      |> assert_has("#audio-error", text: "The import ran out of time.")
    end

    test "never echoes an arbitrary recorded error into the page", %{conn: conn} do
      raw =
        ~s|ffmpeg https://user:s3kr3t-pw@internal.example.com/input failed; dump at /home/deploy/.ssh/id_rsa|

      book = generate(audiobook(title: "Failed With Raw"))

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: raw})

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("#import-status p.font-medium", text: "Failed", exact: true)
        |> assert_has("#audio-error", text: @internal_error)

      # Check the raw HTML too, not just parsed text: the recorded value must
      # not reach element text or attributes.
      session
      |> unwrap(fn view ->
        html = Phoenix.LiveViewTest.render(view)
        # Inspect the full response, including attributes, for leaked diagnostics.
        # credo:disable-for-lines:3 Rbtz.CredoChecks.Refactor.RawHtmlMatchInLiveViewTests
        refute html =~ "s3kr3t-pw"
        refute html =~ "internal.example.com"
        refute html =~ "id_rsa"
        html
      end)
      |> refute_has("main", text: "ffmpeg")
    end

    test "says no diagnostic was recorded when a failure has no error", %{conn: conn} do
      book = generate(audiobook(title: "Bare Failure"))

      assert {:ok, _failed} = Library.mark_failed(book, %{})

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status p.font-medium", text: "Failed", exact: true)
      |> assert_has("main", text: "No diagnostic was recorded")
      |> refute_has("#audio-error")
    end

    test "shows no audio error for a ready audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Ready With Error"))
      master = master_path(book)

      assert {:ok, _ready} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master})

      # Test-only adjustment: no action can leave an error on a ready record,
      # so set the column directly to prove the view follows the saved state
      # instead of the stray diagnostic.
      Repo.query!("UPDATE audiobooks SET last_error = 'ffmpeg failed' WHERE id = $1", [
        Ecto.UUID.dump!(book.id)
      ])

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#import-status p.font-medium", text: "Ready", exact: true)
      |> refute_has("#audio-error")
      |> refute_has("main", text: "Failed")
    end
  end

  describe "Yoto delivery" do
    setup :install_synthetic_vault

    setup do
      Req.Test.verify_on_exit!()
      :ok
    end

    setup {SoundShelf.TmpCase, :setup_tmp_dir}

    setup %{tmp_dir: tmp_dir} do
      storage_root = DeliveryFixture.configured_storage_root()
      input_root = Path.join(tmp_dir, "input")
      fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)

      ExUnit.Callbacks.on_exit(fn ->
        File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
      end)

      {:ok, fixture: fixture}
    end

    test "Send drains the real job and renders the stored playlist association", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider()

      library_before = library_snapshot(fixture)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#send-to-yoto", text: "Send to Yoto")
        |> refute_has("button#send-to-yoto[disabled]")

      session = click_button(session, "Send to Yoto")

      assert_has(session, "button#send-to-yoto[disabled]")
      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto")
      refute_has(session, "#yoto-delivery", text: "%")

      assert {:ok, delivery} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivery.status == :pending
      assert [%Oban.Job{queue: "yoto", max_attempts: 1, args: args}] = yoto_jobs(delivery.id)
      assert args == %{"delivery_id" => delivery.id}

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      assert_has(session, "#yoto-delivery-status", text: @journey_card_id, timeout: 2_000)
      assert_has(session, "#yoto-delivery-status", text: fixture.ready.title)
      refute_has(session, "button#send-to-yoto:not([disabled])")

      assert {:ok, delivered} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivered.status == :delivered
      assert delivered.playlist_id == @journey_card_id
      assert delivered.playlist_title == fixture.ready.title

      assert yoto_journey_requests() == [:upload_url, :put, :poll, :create]
      assert [%Oban.Job{}] = yoto_jobs(delivery.id)
      assert_library_unchanged(fixture, library_before)

      reopened =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      assert_has(reopened, "#yoto-delivery-status", text: @journey_card_id)
      refute_has(reopened, "button#send-to-yoto:not([disabled])")
    end

    test "Send using marked chapters explicitly snapshots the server-side marks", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#send-marked-to-yoto", text: "Send using marked chapters")
        |> assert_has("#yoto-delivery",
          text: "Audio before the first mark becomes an Introduction"
        )
        |> refute_has("button#send-marked-to-yoto[disabled]")

      session = click_button(session, "Send using marked chapters")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)

      assert {:ok, delivery} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivery.status == :pending
      assert delivery.marked_positions_ms == [100]
    end

    test "a real failed drain reports failure and preserves the library", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider(:rejected)
      library_before = library_snapshot(fixture)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Send to Yoto")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, _pending} = Yoto.delivery_for_audiobook(fixture.ready.id)

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      # The settled pre-create failure is the known-safe case: the page
      # shows the bounded reason of the failure code and offers the
      # domain's ordinary retry, while Send stays disabled.
      assert_has(session, "#yoto-delivery-status", text: "could not be sent", timeout: 2_000)
      assert_has(session, "#yoto-delivery-status", text: "The upload to Yoto failed.")
      refute_has(session, "button#send-to-yoto:not([disabled])")
      assert_has(session, "button#retry-yoto-delivery", text: "Retry the Yoto delivery")
      refute_has(session, "button#retry-yoto-delivery[disabled]")

      assert {:ok, failed} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert failed.status == :failed
      assert failed.failure_code == :upload_failed
      assert failed.playlist_id == nil
      assert yoto_journey_requests() == [:upload_url, :put]
      assert_library_unchanged(fixture, library_before)
    end

    test "a second open session follows acceptance and a stale click cannot duplicate the job", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider()

      first = visit(conn, "/audiobooks/#{fixture.ready.id}")

      second =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      stale_socket = live_socket(second)
      first = click_button(first, "Send to Yoto")

      assert_has(first, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, delivery} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert_has(second, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)

      {:noreply, pending_socket} = Show.handle_event("send_to_yoto", %{}, stale_socket)
      assert_receive {:send_to_yoto, :whole_book}
      {:noreply, _refused_socket} = Show.handle_info({:send_to_yoto, :whole_book}, pending_socket)

      assert [%Oban.Job{}] = yoto_jobs(delivery.id)
      assert {:error, _refusal} = Yoto.accept_delivery(fixture.ready.id)

      assert %{success: 1} = drain_yoto()
      assert_has(first, "#yoto-delivery-status", text: @journey_card_id, timeout: 2_000)
      assert_has(second, "#yoto-delivery-status", text: @journey_card_id, timeout: 2_000)
      assert yoto_journey_requests() == [:upload_url, :put, :poll, :create]
      assert [%Oban.Job{}] = yoto_jobs(delivery.id)
    end

    test "delivery is reread from the database when the page is reopened before and after the job",
         %{
           conn: conn,
           fixture: fixture
         } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider()

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Send to Yoto")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)

      # Closing the browser does not cancel the committed queue job.
      view_pid = session.view.pid
      GenServer.stop(view_pid)
      refute Process.alive?(view_pid)

      reopened_pending =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      assert_has(reopened_pending, "#yoto-delivery-status", text: "being sent to Yoto")
      assert_has(reopened_pending, "button#send-to-yoto[disabled]")

      # Close that view too, so the terminal notification is missed before a
      # fresh mount rebuilds from the database.
      pending_view_pid = reopened_pending.view.pid
      GenServer.stop(pending_view_pid)
      refute Process.alive?(pending_view_pid)

      assert %{success: 1} = drain_yoto()

      reopened_done =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      assert_has(reopened_done, "#yoto-delivery-status", text: @journey_card_id)
      refute_has(reopened_done, "button#send-to-yoto:not([disabled])")
    end

    test "a disconnected connection explains why Send is unavailable", %{
      conn: conn,
      fixture: fixture
    } do
      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#send-to-yoto[disabled]")
      |> assert_has("#yoto-delivery", text: "Connect Yoto before sending")
      |> assert_has("#yoto-delivery a[href='/settings/yoto']", text: "Open Yoto settings")
    end

    test "a reconnect-required connection links only to Yoto settings", %{
      conn: conn,
      fixture: fixture
    } do
      connection = DeliveryFixture.connect()
      assert {:ok, _connection} = Yoto.require_reconnection(connection)

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#send-to-yoto[disabled]")
      |> assert_has("#yoto-delivery", text: "Reconnect Yoto before sending")
      |> assert_has("#yoto-delivery a[href='/settings/yoto']", text: "Open Yoto settings")
    end

    test "a processing audiobook explains why Send is unavailable", %{conn: conn} do
      DeliveryFixture.connect()
      book = generate(audiobook(title: "Processing Yoto Book"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#yoto-delivery", text: "available when the audiobook is ready")
      |> assert_has("button#send-to-yoto[disabled]")
      |> refute_has("button#send-to-yoto:not([disabled])")
    end

    test "a failed audiobook explains why Send is unavailable", %{conn: conn} do
      DeliveryFixture.connect()
      book = generate(audiobook(title: "Failed Yoto Book"))
      assert {:ok, _failed} = Library.mark_failed(book, %{})

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("#yoto-delivery", text: "available when the audiobook is ready")
      |> assert_has("button#send-to-yoto[disabled]")
      |> refute_has("button#send-to-yoto:not([disabled])")
    end

    test "an oversized master is ineligible with a bounded reason", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      make_sparse_oversize(Path.join(fixture.storage_root, fixture.master_path))

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#send-to-yoto[disabled]")
      |> assert_has("#yoto-delivery", text: "no larger than 100,000,000 bytes")
    end

    test "marked chapters stay reachable when the whole master is oversized", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      fixture = sparse_marked_fixture(tmp_dir)
      DeliveryFixture.connect()

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#send-to-yoto[disabled]")
        |> assert_has("#yoto-delivery", text: "Whole-book upload accepts audio no larger")
        |> refute_has("button#send-marked-to-yoto[disabled]")

      session = click_button(session, "Send using marked chapters")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, delivery} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivery.status == :pending
      assert delivery.marked_positions_ms == [100]
    end

    test "acceptance rechecks a master removed after the page was opened", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      session = visit(conn, "/audiobooks/#{fixture.ready.id}")
      socket = live_socket(session)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      File.rm!(master_file)

      {:noreply, pending_socket} = Show.handle_event("send_to_yoto", %{}, socket)
      assert_receive {:send_to_yoto, :whole_book}
      {:noreply, refused_socket} = Show.handle_info({:send_to_yoto, :whole_book}, pending_socket)

      assert_has(page_of(conn, refused_socket), "#yoto-delivery-status", text: "cannot be sent")
      assert {:ok, nil} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert yoto_jobs_for_book(fixture.ready.id) == []
    end

    test "a forged send segmentation is rejected instead of becoming whole-book", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      session = visit(conn, "/audiobooks/#{fixture.ready.id}")
      socket = live_socket(session)

      {:noreply, refused_socket} =
        Show.handle_event("send_to_yoto", %{"segmentation" => "whole_book"}, socket)

      refute_receive {:send_to_yoto, _segmentation}
      assert_has(page_of(conn, refused_socket), "#yoto-send-message", text: "could not be sent")
      assert {:ok, nil} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert yoto_jobs_for_book(fixture.ready.id) == []
    end

    test "a refusal disappears behind the persisted delivery accepted in another tab", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      first = visit(conn, "/audiobooks/#{fixture.ready.id}")

      second =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      master_file = Path.join(fixture.storage_root, fixture.master_path)
      master_bytes = File.read!(master_file)
      File.rm!(master_file)

      first = click_button(first, "Send to Yoto")
      assert_has(first, "#yoto-send-message", text: "cannot be sent", timeout: 2_000)
      assert {:ok, nil} = Yoto.delivery_for_audiobook(fixture.ready.id)

      File.write!(master_file, master_bytes)
      File.chmod!(master_file, 0o600)
      second = click_button(second, "Send to Yoto")
      assert_has(second, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, delivery} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivery.status == :pending

      assert_has(first, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      refute_has(first, "#yoto-delivery-status", text: "cannot be sent")
    end

    test "failed unknown and delivered states have fixed presentation and no active Send", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, failed} = Yoto.fail_pending_delivery(delivery, :master_unavailable)
      assert failed.status == :failed

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "could not be sent")
      |> refute_has("button#send-to-yoto:not([disabled])")
      |> refute_has("#yoto-delivery", text: "Retry")
    end

    test "a creating delivery keeps the same bounded pending presentation", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert claimed.status == :creating

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "being sent to Yoto")
      |> assert_has("button#send-to-yoto[disabled]")
      |> refute_has("#yoto-delivery", text: "%")
    end

    test "an unknown delivery warns without retry and a delivered delivery shows escaped association",
         %{
           conn: conn,
           fixture: fixture,
           tmp_dir: tmp_dir
         } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert {:ok, unknown} = Yoto.mark_delivery_unknown(claimed)
      assert unknown.status == :unknown

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "outcome is uncertain")
      |> refute_has("button#send-to-yoto:not([disabled])")
      |> refute_has("#yoto-delivery", text: "Retry")

      delivered_fixture =
        DeliveryFixture.ready_audiobook_in_storage(
          DeliveryFixture.configured_storage_root(),
          Path.join(tmp_dir, "delivered-input"),
          "Delivered Book"
        )

      ExUnit.Callbacks.on_exit(fn ->
        File.rm_rf(
          Path.join(
            DeliveryFixture.configured_storage_root(),
            delivered_fixture.ready.storage_directory
          )
        )
      end)

      assert {:ok, delivered_delivery} = Yoto.accept_delivery(delivered_fixture.ready.id)
      assert {:ok, claimed_delivered} = Yoto.claim_delivery_creation(delivered_delivery)

      assert {:ok, delivered} =
               Yoto.complete_delivery(claimed_delivered, "XY12Z", "<b>Playlist</b>")

      assert delivered.status == :delivered

      delivered_session =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{delivered_fixture.ready.id}")

      assert_has(delivered_session, "#yoto-delivery-status", text: "Sent to Yoto")
      assert_has(delivered_session, "#yoto-delivery-status", text: "<b>Playlist</b>")
      assert_has(delivered_session, "#yoto-delivery-status", text: "XY12Z")
      refute_has(delivered_session, "#yoto-delivery b")
      refute_has(delivered_session, "button#send-to-yoto:not([disabled])")
    end

    test "a delivery message for another audiobook does not change this page", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      session = visit(conn, "/audiobooks/#{fixture.ready.id}")
      send(session.view.pid, {:yoto_delivery_changed, Ecto.UUID.generate()})

      assert_has(session, "button#send-to-yoto", text: "Send to Yoto")
      refute_has(session, "button#send-to-yoto[disabled]")
    end

    test "a delivery read failure fails closed instead of looking sendable", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      Repo.query!("ALTER TABLE yoto_deliveries RENAME COLUMN status TO status_unreadable")

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "could not be read")
      |> refute_has("button#send-to-yoto:not([disabled])")
    end

    test "retrying a settled failure accepts one replacement job and removes the control", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider(:rejected)
      library_before = library_snapshot(fixture)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Send to Yoto")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)

      assert {:ok, %SoundShelf.Yoto.Delivery{} = delivery} =
               Yoto.delivery_for_audiobook(fixture.ready.id)

      assert %{success: 1} = drain_yoto()

      assert_has(session, "button#retry-yoto-delivery", timeout: 2_000)
      assert yoto_journey_requests() == [:upload_url, :put]

      # The click accepts the domain retry: the durable pending state shows
      # the generic accepted text, the Retry control is gone and Send stays
      # disabled. Exactly one replacement job carries the same delivery ID.
      session = click_button(session, "Retry the Yoto delivery")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      refute_has(session, "button#retry-yoto-delivery")
      refute_has(session, "button#send-to-yoto:not([disabled])")

      assert {:ok, retried} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert retried.id == delivery.id
      assert retried.status == :pending
      assert retried.failure_code == nil

      assert [%Oban.Job{}, %Oban.Job{state: "available", args: args}] = yoto_jobs(delivery.id)
      assert args == %{"delivery_id" => delivery.id}

      # The replacement job is a real delivery: drained against a working
      # provider it creates exactly one playlist and completes the row.
      stub_yoto_journey_provider()

      assert %{success: 1} = drain_yoto()

      assert_has(session, "#yoto-delivery-status", text: @journey_card_id, timeout: 2_000)
      assert {:ok, delivered} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert delivered.status == :delivered
      assert delivered.playlist_id == @journey_card_id

      assert yoto_journey_requests() == [:upload_url, :put, :poll, :create]
      assert_library_unchanged(fixture, library_before)
    end

    test "an active failed row offers no retry until the job settles", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)
      assert failed.status == :failed

      # The job is still active, so the failure presentation has no Retry:
      # an active job means the outcome is not yet known to be settled.
      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("#yoto-delivery-status", text: "could not be sent")
        |> refute_has("button#retry-yoto-delivery")

      # Once the job is observably gone, the settlement invalidation rereads
      # the fresh state and the domain read permits the retry.
      finish_delivery_job(delivery.id)
      send(session.view.pid, {:yoto_delivery_changed, fixture.ready.id})

      assert_has(session, "button#retry-yoto-delivery", timeout: 2_000)
    end

    test "a crashed delivery job turns the open page uncertain without a reload", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_yoto_journey_provider(:ok, :crash)
      library_before = library_snapshot(fixture)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Send to Yoto")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, %SoundShelf.Yoto.Delivery{}} = Yoto.delivery_for_audiobook(fixture.ready.id)

      # The crash at create entry settles the job as a discard without any
      # worker notification. The settlement listener announces it, and the
      # already-open page rereads into the uncertain presentation: no Send,
      # no Retry, no progress, only the bounded guidance.
      assert %{discard: 1} = drain_yoto()

      assert_has(session, "#yoto-delivery-status", text: "outcome is uncertain", timeout: 2_000)
      assert_has(session, "#yoto-delivery-status", text: "Check the Yoto app.")
      refute_has(session, "button#send-to-yoto")
      refute_has(session, "button#retry-yoto-delivery")
      refute_has(session, "#yoto-delivery", text: "%")

      assert {:ok, creating} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert creating.status == :creating
      assert creating.playlist_id == nil

      # The create never reached the provider.
      assert yoto_journey_requests() == [:upload_url, :put, :poll]
      assert_library_unchanged(fixture, library_before)
    end

    test "an orphaned executing delivery job rescued by Lifeline turns the open page uncertain",
         %{
           conn: conn,
           fixture: fixture
         } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert claimed.status == :creating

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("#yoto-delivery-status", text: "being sent to Yoto")

      # The worker died after the queue handed the job out: the job remains
      # executing with its one attempt exhausted, while the delivery row
      # stays creating. Oban Lifeline is the real owner of this settlement;
      # it discards the orphan and emits only the job ID, queue and state.
      job_record =
        case yoto_jobs(delivery.id) do
          [job] -> job
          jobs -> flunk("expected exactly one yoto job, got #{length(jobs)}")
        end

      job_record
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: 1,
        attempted_at: DateTime.add(DateTime.utc_now(), -2, :second)
      )
      |> Repo.update!()

      Phoenix.PubSub.subscribe(SoundShelf.PubSub, Yoto.delivery_topic!(fixture.ready.id))
      rescue_orphaned_jobs!()

      assert Repo.get!(Oban.Job, job_record.id).state == "discarded"
      assert_received {:yoto_delivery_changed, announced_id}
      assert announced_id == fixture.ready.id
      assert_has(session, "#yoto-delivery-status", text: "outcome is uncertain", timeout: 2_000)
      assert_has(session, "#yoto-delivery-status", text: "Check the Yoto app.")
      refute_has(session, "button#send-to-yoto")
      refute_has(session, "button#retry-yoto-delivery")
      refute_has(session, "#yoto-delivery", text: "%")

      assert {:ok, still_creating} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert still_creating.status == :creating
      assert still_creating.playlist_id == nil
    end

    test "a stopped creating delivery is uncertain on open and after a reload", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert claimed.status == :creating
      finish_delivery_job(delivery.id)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("#yoto-delivery-status", text: "outcome is uncertain")
        |> assert_has("#yoto-delivery-status", text: "Check the Yoto app.")
        |> refute_has("button#send-to-yoto")
        |> refute_has("button#retry-yoto-delivery")
        |> refute_has("#yoto-delivery", text: "%")

      GenServer.stop(session.view.pid)

      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "outcome is uncertain")
      |> refute_has("button#send-to-yoto")
      |> refute_has("button#retry-yoto-delivery")
    end

    test "an unknown delivery stays uncertain after a reload", %{conn: conn, fixture: fixture} do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert {:ok, unknown} = Yoto.mark_delivery_unknown(claimed)
      assert unknown.status == :unknown
      finish_delivery_job(delivery.id)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("#yoto-delivery-status", text: "outcome is uncertain")
        |> refute_has("button#send-to-yoto")
        |> refute_has("button#retry-yoto-delivery")

      GenServer.stop(session.view.pid)

      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "outcome is uncertain")
      |> assert_has("#yoto-delivery-status", text: "Check the Yoto app.")
      |> refute_has("button#send-to-yoto")
      |> refute_has("button#retry-yoto-delivery")
    end

    test "neither a send nor a retry event can bypass an uncertain delivery", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      assert {:ok, _claimed} = Yoto.claim_delivery_creation(delivery)
      finish_delivery_job(delivery.id)

      for status_step <- [:creating, :unknown] do
        if status_step == :unknown do
          assert {:ok, _unknown} =
                   delivery.id
                   |> Yoto.get_delivery!()
                   |> Yoto.mark_delivery_unknown()
        end

        session = visit(conn, "/audiobooks/#{fixture.ready.id}")
        socket = live_socket(session)

        {:noreply, send_socket} = Show.handle_event("send_to_yoto", %{}, socket)
        if send_socket.assigns[:sending], do: assert_receive(:send_to_yoto, 100)
        {:noreply, retry_socket} = Show.handle_event("retry_yoto_delivery", %{}, socket)

        if retry_socket.assigns[:retrying_delivery] do
          assert_receive :retry_yoto_delivery
          {:noreply, _socket} = Show.handle_info(:retry_yoto_delivery, retry_socket)
        end

        assert {:ok, unchanged} = Yoto.delivery_for_audiobook(fixture.ready.id)
        assert unchanged.status == status_step
        assert [%Oban.Job{}] = yoto_jobs(delivery.id)
      end
    end

    test "marked retry is labeled and reuses its snapshot on an oversized master", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      fixture = sparse_marked_fixture(tmp_dir, sparse?: false)
      DeliveryFixture.connect()

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      finish_delivery_job(delivery.id)
      assert {:ok, _failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)

      # The live draft changed after acceptance, while the persisted snapshot
      # remains the only starts retry may use. The sparse valid AAC master is
      # over the whole-book byte ceiling but not over the marked-source gate.
      assert {:ok, _later_mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 200},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      make_sparse_oversize(Path.join(fixture.storage_root, fixture.master_path))

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#retry-yoto-delivery", text: "Retry the marked-chapter delivery")

      session = click_button(session, "Retry the marked-chapter delivery")

      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      assert {:ok, retried} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert retried.id == delivery.id
      assert retried.status == :pending
      assert retried.marked_positions_ms == [100]

      assert [%Oban.Job{}, %Oban.Job{state: "available", args: args}] = yoto_jobs(delivery.id)
      assert args == %{"delivery_id" => delivery.id}
    end

    test "an oversized failed whole-book delivery still hides retry", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)
      assert {:ok, _failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)
      make_sparse_oversize(Path.join(fixture.storage_root, fixture.master_path))

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "could not be sent")
      |> refute_has("button#retry-yoto-delivery")
    end

    test "a retry accepted in one tab removes the control in the other", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)
      assert {:ok, _failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)

      first =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#retry-yoto-delivery")

      second =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#retry-yoto-delivery")

      first = click_button(first, "Retry the Yoto delivery")

      assert_has(first, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      refute_has(first, "button#retry-yoto-delivery")

      # The after-commit announcement rereads the second tab: it follows the
      # acceptance instead of offering a stale retry.
      assert_has(second, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)
      refute_has(second, "button#retry-yoto-delivery")

      assert {:ok, retried} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert retried.status == :pending

      assert [%Oban.Job{}, %Oban.Job{state: "available"}] = yoto_jobs(delivery.id)
    end

    test "a retry whose job cannot start explains the refusal instead of failing silently", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)
      assert {:ok, _failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#retry-yoto-delivery")

      # The forced insertion failure runs in this process because the test
      # invokes the LiveView callback directly. It exercises the same domain
      # refusal the click reaches, without changing production job shape.
      Process.put({EnqueueDelivery, :insert}, fn _job -> {:error, %Ecto.Changeset{}} end)

      socket = live_socket(session)
      {:noreply, pending_socket} = Show.handle_event("retry_yoto_delivery", %{}, socket)
      assert_receive :retry_yoto_delivery
      {:noreply, refused_socket} = Show.handle_info(:retry_yoto_delivery, pending_socket)

      assert_has(page_of(conn, refused_socket), "#yoto-retry-message", text: "The retry was not accepted.")

      assert {:ok, still_failed} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert still_failed.status == :failed
      assert [%Oban.Job{}] = yoto_jobs(delivery.id)
    end

    test "a stale or repeated retry event cannot duplicate the replacement job", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)
      assert {:ok, _failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#retry-yoto-delivery")

      socket = live_socket(session)
      session = click_button(session, "Retry the Yoto delivery")
      assert_has(session, "#yoto-delivery-status", text: "being sent to Yoto", timeout: 2_000)

      # The stale socket of before the click, and a repeated event on the
      # answered click, both reread instead of retrying again.
      {:noreply, stale} = Show.handle_event("retry_yoto_delivery", %{}, socket)

      if stale.assigns[:retrying_delivery] do
        assert_receive :retry_yoto_delivery
        {:noreply, _socket} = Show.handle_info(:retry_yoto_delivery, stale)
      end

      fresh_socket = live_socket(session)
      {:noreply, repeated} = Show.handle_event("retry_yoto_delivery", %{}, fresh_socket)
      refute repeated.assigns[:retrying_delivery]

      assert {:ok, retried} = Yoto.delivery_for_audiobook(fixture.ready.id)
      assert retried.status == :pending
      assert [%Oban.Job{}, %Oban.Job{state: "available"}] = yoto_jobs(delivery.id)
    end

    test "each failure code renders its fixed bounded reason", %{conn: _conn, fixture: fixture} do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)

      expectations = [
        {:master_unavailable, "The master file is missing or unreadable.", false},
        {:too_large, "no larger than 100,000,000 bytes", false},
        {:too_long, "SoundShelf's former audio duration limit", false},
        {:invalid_media, "master audio could not be validated", false},
        {:unknown_duration, "master audio could not be validated", false},
        {:reconnect_required, "Yoto must be reconnected", true},
        {:connection_unavailable, "The Yoto connection is unavailable.", true},
        {:upload_failed, "The upload to Yoto failed.", false},
        {:transcode_failed, "Yoto could not prepare the audio.", false},
        {:transcode_timeout, "Yoto took too long to prepare the audio.", false},
        {:invalid_playlist, "The playlist details could not be used.", false}
      ]

      for {code, message, settings_link?} <- expectations do
        set_delivery_failure(delivery.id, code)

        session =
          build_conn()
          |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
          |> visit("/audiobooks/#{fixture.ready.id}")
          |> assert_has("#yoto-delivery-status", text: "could not be sent")
          |> assert_has("#yoto-delivery-status", text: message)

        if settings_link? do
          assert_has(session, "#yoto-delivery a[href='/settings/yoto']", text: "Open Yoto settings")
        else
          refute_has(session, "#yoto-delivery a[href='/settings/yoto']")
        end
      end
    end

    test "an absent failure code falls back to the fixed generic reason without diagnostics", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
      finish_delivery_job(delivery.id)
      set_delivery_failure(delivery.id, nil)

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("#yoto-delivery-status", text: "could not be sent to Yoto")
      |> refute_has("#yoto-delivery a[href='/settings/yoto']")
      |> refute_has("#yoto-delivery", text: "Ash.")
      |> refute_has("#yoto-delivery", text: " Req.")
    end
  end

  describe "Yoto append" do
    setup :install_synthetic_vault

    setup do
      Req.Test.verify_on_exit!()
      :ok
    end

    setup {SoundShelf.TmpCase, :setup_tmp_dir}

    setup %{tmp_dir: tmp_dir} do
      storage_root = DeliveryFixture.configured_storage_root()
      input_root = Path.join(tmp_dir, "input")
      fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)

      ExUnit.Callbacks.on_exit(fn ->
        File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
      end)

      {:ok, fixture: fixture}
    end

    test "choose, confirm and drain renders the settled addition", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      stub_append_provider(append_happy_responses())

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> assert_has("button#open-append-picker")
        |> click_button("Add to an existing playlist")

      # The picker loaded the owned playlists live from the provider.
      assert_has(session, "#yoto-append-picker", text: @append_playlist_title, timeout: 2_000)
      assert_has(session, "#yoto-target-#{@append_playlist_id}", text: @append_playlist_id)

      session = click_button(session, @append_playlist_title)

      assert_has(session, "#yoto-append-confirm", text: @append_playlist_title)
      assert_has(session, "#yoto-append-confirm", text: fixture.ready.title)

      session = click_button(session, "Add the whole book")

      # The accepted append renders its in-flight state, and the picker closed.
      assert_has(session, "#yoto-append-list",
        text: "being added to the playlist",
        timeout: 2_000
      )

      assert_has(session, "#yoto-append-list", text: @append_playlist_title)
      refute_has(session, "#yoto-append-picker")

      assert {:ok, [append]} = Yoto.appends_for_audiobook(fixture.ready.id)
      assert append.status == :pending
      assert append.playlist_id == @append_playlist_id

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      # The committed completion reaches the page through the announcement.
      assert_has(session, "#yoto-append-list", text: "Added to the playlist.", timeout: 2_000)
      refute_has(session, "#yoto-append", text: "%")

      assert {:ok, [settled]} = Yoto.appends_for_audiobook(fixture.ready.id)
      assert settled.status == :appended

      kinds = append_provider_kinds()

      assert kinds == [
               :list_mine,
               :list_mine,
               :get_card,
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update,
               :get_card
             ]

      # A reopened page reads the persisted state.
      reopened =
        build_conn()
        |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
        |> visit("/audiobooks/#{fixture.ready.id}")

      assert_has(reopened, "#yoto-append-list", text: "Added to the playlist.")
      assert_has(reopened, "#yoto-append-list", text: @append_playlist_title)
    end

    test "Add using marked chapters accepts the marked snapshot explicitly", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.get_card_response(append_valid_card())
      ])

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Add to an existing playlist")
        |> click_button(@append_playlist_title)

      assert_has(session, "button#confirm-append", text: "Add the whole book")
      assert_has(session, "button#confirm-append-marked", text: "Add using marked chapters")

      session = click_button(session, "Add using marked chapters")

      assert_has(session, "#yoto-append-list",
        text: "being added to the playlist",
        timeout: 2_000
      )

      assert {:ok, [append]} = Yoto.appends_for_audiobook(fixture.ready.id)
      assert append.status == :pending
      assert append.marked_positions_ms == [100]
    end

    test "a forged append segmentation is rejected instead of becoming whole-book", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}])
      ])

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Add to an existing playlist")
        |> click_button(@append_playlist_title)

      socket = live_socket(session)

      {:noreply, refused_socket} =
        Show.handle_event("confirm_append", %{"segmentation" => "whole_book"}, socket)

      refute_receive {:perform_append, _segmentation}
      assert_has(page_of(conn, refused_socket), "#yoto-append-message", text: "not accepted")
      assert {:ok, []} = Yoto.appends_for_audiobook(fixture.ready.id)
    end

    test "the picker button is disabled without a connection", %{conn: conn, fixture: fixture} do
      # No DeliveryFixture.connect(): there is no connection at all, so the
      # control is gated instead of opening a picker that can only fail.
      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#open-append-picker[disabled]")
      |> refute_has("#yoto-append-error")
      |> refute_has("#yoto-append-picker")
    end

    test "the picker button is disabled when the master is ineligible", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()
      fixture.storage_root |> Path.join(fixture.master_path) |> File.rm!()

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#open-append-picker[disabled]")
      |> refute_has("#yoto-append-picker")
    end

    test "a refused acceptance explains with fixed text", %{conn: conn, fixture: fixture} do
      DeliveryFixture.connect()

      # The picker shows the target, but the authoritative revalidation at
      # acceptance reads it as no longer owned: the submitted target ID is
      # always revalidated server-side, never trusted from the picker.
      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.list_mine_response([]),
        ProviderStub.get_card_response(append_valid_card())
      ])

      session =
        conn
        |> visit("/audiobooks/#{fixture.ready.id}")
        |> click_button("Add to an existing playlist")
        |> click_button(@append_playlist_title)
        |> click_button("Add the whole book")

      assert_has(session, "#yoto-append-message",
        text: "not owned by the connected Yoto account",
        timeout: 2_000
      )

      assert {:ok, []} = Yoto.appends_for_audiobook(fixture.ready.id)
    end

    test "an unconfirmed append explains the operator path without a retry control", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.get_card_response(append_valid_card())
      ])

      assert {:ok, append} = Yoto.accept_append(fixture.ready.id, @append_playlist_id)
      ProviderStub.receive_provider_requests(2)

      assert {:ok, claimed} = Yoto.claim_append_write(append)

      assert {:ok, _unconfirmed} = Yoto.mark_append_unconfirmed(claimed)

      session = visit(conn, "/audiobooks/#{fixture.ready.id}")

      assert_has(session, "#yoto-append-list", text: "uncertain")
      assert_has(session, "#yoto-append-list", text: "operator investigation")
      refute_has(session, "#yoto-append-list button")
    end

    test "a stale appending row without an executor explains the uncertain outcome", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.get_card_response(append_valid_card())
      ])

      assert {:ok, append} = Yoto.accept_append(fixture.ready.id, @append_playlist_id)
      ProviderStub.receive_provider_requests(2)

      # The write was claimed, then the job died before any settlement: the
      # row still reads appending, but no executor exists. The page must
      # never present it as being added.
      assert {:ok, _claimed} = Yoto.claim_append_write(append)
      finish_append_job(append.id)

      session = visit(conn, "/audiobooks/#{fixture.ready.id}")

      assert_has(session, "#yoto-append-list", text: "uncertain")
      assert_has(session, "#yoto-append-list", text: "operator investigation")
      refute_has(session, "#yoto-append-list", text: "being added")
    end

    test "a pending row behind a target hold says it is waiting", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      stub_append_provider([
        ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}]),
        ProviderStub.get_card_response(append_valid_card())
      ])

      assert {:ok, append} = Yoto.accept_append(fixture.ready.id, @append_playlist_id)
      ProviderStub.receive_provider_requests(2)

      # A different audiobook's unresolved unconfirmed row holds the same
      # target: this row cannot proceed until an operator resolves it, and
      # the page must say so instead of claiming it is being added.
      other_book = generate(audiobook(title: "Other Book"))

      Repo.insert!(%SoundShelf.Yoto.Append{
        audiobook_id: other_book.id,
        playlist_id: @append_playlist_id,
        playlist_title: @append_playlist_title,
        owner_user_id: @append_owner_user_id,
        status: :unconfirmed
      })

      session = visit(conn, "/audiobooks/#{fixture.ready.id}")

      assert_has(session, "#yoto-append-row-#{append.id}", text: "Waiting for another addition")
    end

    test "the picker button is disabled when the read grant is missing", %{
      conn: conn,
      fixture: fixture
    } do
      DeliveryFixture.connect()

      # A pre-upgrade connection: valid tokens, but the stored grants predate
      # the user:content:view requirement. The control is gated instead of
      # opening a picker whose target details cannot be read.
      Repo.query!("UPDATE yoto_connection SET scopes = ARRAY['user:content:manage', 'offline_access'] WHERE slot = 1")

      conn
      |> visit("/audiobooks/#{fixture.ready.id}")
      |> assert_has("button#open-append-picker[disabled]")
      |> refute_has("#yoto-append-error")
      |> refute_has("#yoto-append-picker")
    end
  end

  describe "shared chrome" do
    test "provides landmarks, a skip link, a page title and named theme buttons", %{conn: conn} do
      book = generate(audiobook(title: "Chrome Book"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("a[href='#main']", text: "Skip to main content")
      |> assert_has("main#main")
      |> assert_has("nav[aria-label='Primary'] a[href='/']", text: "SoundShelf")
      |> assert_has("nav[aria-label='Primary'] a[href='/audiobooks']", text: "Library")
      |> assert_has("button[aria-label='System theme']")
      |> assert_has("button[aria-label='Light theme']")
      |> assert_has("button[aria-label='Dark theme']")
      |> assert_has("title", text: "Chrome Book · SoundShelf")
    end

    test "announces the live status and labels the controls", %{conn: conn} do
      book = generate(audiobook(title: "Announced Book"))

      assert {:ok, _failed} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "The import ran out of time."})

      conn
      |> visit("/audiobooks/#{book.id}")
      # the status is announced, and the retry is a named button
      |> assert_has("#import-status[role='status'][aria-live='polite']")
      |> assert_has("button#retry-button", text: "Retry the import")
      |> refute_has("button#retry-button[disabled]")
    end
  end

  describe "missing audiobooks" do
    test "a malformed id gets the existing Not Found response", %{conn: conn} do
      {404, _headers, body} =
        assert_error_sent(404, fn -> get(conn, ~p"/audiobooks/not-a-uuid") end)

      assert body =~ "Not Found"
    end

    test "an unknown valid id gets the existing Not Found response", %{conn: conn} do
      {404, _headers, body} =
        assert_error_sent(404, fn -> get(conn, "/audiobooks/#{Ecto.UUID.generate()}") end)

      assert body =~ "Not Found"
    end

    test "an id requested through a PhoenixTest journey also gets a real 404", %{conn: conn} do
      {404, _headers, body} =
        assert_error_sent(404, fn -> visit(conn, "/audiobooks/not-a-uuid") end)

      assert body =~ "Not Found"
    end

    test "a read failure is a 500, not a missing audiobook", %{conn: conn} do
      book = generate(audiobook(title: "Unreachable Book"))

      # Test-only adjustment: break the read for this sandbox transaction so
      # the failure cannot pass for a missing record.
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

      {500, _headers, _body} =
        assert_error_sent(500, fn -> get(conn, "/audiobooks/#{book.id}") end)
    end
  end

  # The published master of a ready audiobook. The detail page never
  # resolves a file, so the name is only a reference for the record.
  defp master_path(book), do: book.storage_directory <> "/master.m4a"

  # The socket of the connected page, as the LiveView process holds it.
  #
  # The page polls itself, so a narrow test has to reach the socket of the
  # running page to look at its pending timer or to call its callbacks.
  # The socket is read from the LiveView process and handed to the test
  # process; no production hook is added for it.
  defp live_socket(session) do
    test = self()

    session
    |> unwrap(fn view ->
      send(test, {:live_socket, :sys.get_state(view.pid).socket})
      "socket"
    end)

    assert_receive {:live_socket, socket}
    socket
  end

  # The page a socket would show, as a page the PhoenixTest assertions can
  # read.
  defp page_of(conn, socket) do
    page = Show.render(socket.assigns)
    html = Phoenix.LiveViewTest.rendered_to_string(page)

    with_type = Plug.Conn.put_resp_header(conn, "content-type", "text/html")
    sent = %{with_type | state: :sent, status: 200, resp_body: html}

    PhoenixTest.Static.build(sent)
  end

  # The waiting timer of the page is cancelled, so only an announcement can
  # move the page. The pending chain stays in the socket, so the page still
  # knows that it waits.
  #
  # This is the narrow seam of the announcement tests: the timer of the
  # running page is stopped from the test, so the reconciliation of the
  # waiting poll cannot be mistaken for the effect of an announcement.
  defp cancel_waiting_timer(session) do
    socket = live_socket(session)

    case socket.assigns[:poll_timer] do
      %{timer: timer} -> Process.cancel_timer(timer)
      _none -> :ok
    end
  end

  # The controlled transaction fault of the retry test: the job of the retry
  # removes the audiobook, so the follow-up read of the page finds nothing.
  # The trigger lives in this test's transaction and is rolled back with it.
  defp remove_audiobook_after_job do
    Repo.query!("""
    CREATE FUNCTION remove_audiobook_after_job() RETURNS trigger AS $body$
    BEGIN
      DELETE FROM audiobooks WHERE id = (NEW.args->>'audiobook_id')::uuid;
      RETURN NEW;
    END;
    $body$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER remove_audiobook_after_job
    AFTER INSERT ON oban_jobs
    FOR EACH ROW EXECUTE FUNCTION remove_audiobook_after_job()
    """)
  end

  # The backup of the audiobook, so the fault can be repaired.
  defp backup_audiobook(audiobook_id) do
    Repo.query!(
      "CREATE TEMP TABLE audiobook_backup AS SELECT * FROM audiobooks WHERE id = $1",
      [Ecto.UUID.dump!(audiobook_id)]
    )
  end

  # The audiobook comes back in the state the retry left it in.
  defp restore_audiobook(audiobook_id) do
    Repo.query!("INSERT INTO audiobooks SELECT * FROM audiobook_backup")

    Repo.query!(
      "UPDATE audiobooks SET state = 'processing', last_error = NULL, activity = NULL WHERE id = $1",
      [Ecto.UUID.dump!(audiobook_id)]
    )
  end

  # The job of the first attempt is over, so a deliberate retry can start a
  # fresh import.
  defp finish_old_job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  # The job of the audiobook runs, so the import really runs. Oban's
  # persisted claim data is part of the execution identity.
  defp running_job(audiobook_id) do
    attempted_at = DateTime.utc_now(:microsecond)
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: "executing", attempt: 1, attempted_at: attempted_at])
    Repo.one!(query)
  end

  # A job identity that no rendered timestamp or UUID can contain, so an
  # absence assertion can search the rendered text.
  defp with_distinctive_identity(job) do
    id = 7_000_000_000 + job.id

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [id: id])

    %{job | id: id}
  end

  defp record_stage(book, job, stage) do
    assert {:ok, updated} =
             Library.record_import_stage(book, %{},
               private_arguments: %{
                 stage: stage,
                 job_id: job.id,
                 attempt: job.attempt,
                 attempted_at: job.attempted_at
               }
             )

    updated
  end

  # The import job of the audiobook as the queue executes it: state,
  # attempt and attempt time, reloaded as the queue would hold it.
  defp executing_job(audiobook_id, attempt \\ 1) do
    attempted_at = DateTime.utc_now()

    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query,
      set: [state: "executing", attempt: attempt, attempted_at: attempted_at]
    )

    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.one!(query)
  end

  # A live owner process with a controlled lifetime.
  defp owner do
    spawn(fn -> Process.sleep(30_000) end)
  end

  defp stop_owner(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
  end

  # The job of the audiobook waits for its next attempt. Its persisted
  # attempt data still names the attempt that failed.
  defp waiting_job(audiobook_id) do
    attempted_at = DateTime.utc_now(:microsecond)
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: "retryable", attempt: 1, attempted_at: attempted_at])
    Repo.one!(query)
  end

  defp job_state(audiobook_id, state) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: state])
  end

  # The jobs the queue still owns for one audiobook.
  defp active_jobs(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.args["audiobook_id"] == ^audiobook_id and job.state in ^@active_states
      )

    Repo.all(query)
  end

  defp stub_yoto_journey_provider(put_result \\ :ok, create_result \\ :ok) do
    test = self()

    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})

    Req.Test.stub(self(), fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      kind = journey_request_kind(conn)

      # A crash at create entry happens before the provider could record
      # the create: no request observation is sent for it.
      unless kind == :create and create_result == :crash do
        send(test, {:yoto_journey_request, kind, body})
      end

      journey_response(conn, kind, put_result, create_result)
    end)
  end

  defp journey_request_kind(conn) do
    case {conn.method, conn.request_path} do
      {"GET", "/media/transcode/audio/uploadUrl"} -> :upload_url
      {"PUT", _path} -> :put
      {"GET", "/media/upload/" <> _path} -> :poll
      {"POST", "/content"} -> :create
      _unexpected -> :unexpected
    end
  end

  defp journey_response(conn, :upload_url, _put_result, _create_result) do
    send_journey_json(conn, %{
      "upload" => %{"uploadId" => @journey_upload_id, "uploadUrl" => @journey_signed_url}
    })
  end

  defp journey_response(conn, :put, :ok, _create_result),
    do: Plug.Conn.send_resp(conn, :ok, "")

  defp journey_response(conn, :put, :rejected, _create_result),
    do: Plug.Conn.send_resp(conn, :forbidden, "rejected")

  defp journey_response(conn, :poll, _put_result, _create_result) do
    send_journey_json(conn, %{
      "transcode" => %{
        "transcodedSha256" => @journey_transcoded_hash,
        "transcodedInfo" => %{
          "duration" => 12.5,
          "fileSize" => 200_000,
          "channels" => 2,
          "format" => "aac"
        }
      }
    })
  end

  defp journey_response(conn, :create, _put_result, :ok),
    do: send_journey_json(conn, %{"card" => %{"cardId" => @journey_card_id}})

  defp journey_response(_conn, :create, _put_result, :crash),
    do: raise("simulated create entry crash")

  defp journey_response(conn, _unexpected, _put_result, _create_result),
    do: Plug.Conn.send_resp(conn, :internal_server_error, "unexpected")

  defp send_journey_json(conn, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(:ok, Jason.encode!(body))
  end

  defp yoto_journey_requests do
    receive do
      {:yoto_journey_request, kind, _body} -> [kind | yoto_journey_requests()]
    after
      0 -> []
    end
  end

  defp drain_yoto, do: Oban.drain_queue(queue: :yoto)

  # The delivery job is observably over: the queue no longer owns it, in
  # whatever terminal state its history records.
  defp finish_delivery_job(delivery_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == "SoundShelf.Yoto.DeliveryWorker" and
            job.args["delivery_id"] == ^delivery_id
      )

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  defp finish_append_job(append_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == "SoundShelf.Yoto.AppendWorker" and
            job.args["append_id"] == ^append_id
      )

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  # A failed row with the given code, written directly so the presentation
  # of every safe code can be checked without reenacting each failure.
  defp set_delivery_failure(delivery_id, failure_code) do
    {:ok, %{num_rows: 1}} =
      Repo.query(
        "UPDATE yoto_deliveries SET status = 'failed', failure_code = $2 WHERE id = $1",
        [Ecto.UUID.dump!(delivery_id), failure_code && Atom.to_string(failure_code)]
      )

    :ok
  end

  # A real isolated Oban instance runs the real Lifeline plugin against the
  # same job table. The test sends the plugin one rescue tick and uses the
  # GenServer call that follows it as the synchronization point: when the
  # state answer returns, the rescue transaction and its telemetry handlers
  # have completed. No queue or consumer is part of the instance.
  defp rescue_orphaned_jobs! do
    name = SoundShelf.LifelineRegressionOban

    start_supervised!(
      {Oban,
       [
         name: name,
         repo: Repo,
         engine: Oban.Engines.Basic,
         notifier: {Oban.Notifiers.Isolated, []},
         peer: {Oban.Peers.Isolated, leader?: true},
         plugins: [{Oban.Lifeline, [interval: 60_000, rescue_after: 1]}],
         queues: [],
         stager: false
       ]}
    )

    lifeline = Oban.Registry.whereis(name, {:plugin, Oban.Lifeline})
    send(lifeline, :rescue)
    _state = :sys.get_state(lifeline)
    :ok
  end

  defp yoto_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == "SoundShelf.Yoto.DeliveryWorker" and
            job.args["delivery_id"] == ^delivery_id,
        order_by: [asc: job.id]
      )

    Repo.all(query)
  end

  defp yoto_jobs_for_book(audiobook_id) do
    case Yoto.delivery_for_audiobook(audiobook_id) do
      {:ok, nil} -> []
      {:ok, delivery} -> yoto_jobs(delivery.id)
    end
  end

  defp import_job_count(audiobook_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == "SoundShelf.Library.ImportWorker" and
            job.args["audiobook_id"] == ^audiobook_id
      )

    Repo.aggregate(query, :count)
  end

  defp library_snapshot(fixture) do
    book = Library.get_audiobook!(fixture.ready.id)
    master_file = Path.join(fixture.storage_root, fixture.master_path)

    %{
      book: Map.take(book, @library_snapshot_fields),
      master_bytes: File.read!(master_file),
      import_jobs: import_job_count(fixture.ready.id)
    }
  end

  defp assert_library_unchanged(fixture, snapshot) do
    book_after = Library.get_audiobook!(fixture.ready.id)
    assert Map.take(book_after, @library_snapshot_fields) == snapshot.book

    master_file = Path.join(fixture.storage_root, fixture.master_path)
    assert File.read!(master_file) == snapshot.master_bytes
    assert import_job_count(fixture.ready.id) == snapshot.import_jobs

    download =
      build_conn()
      |> get("/audiobooks/#{fixture.ready.id}/download")

    assert response(download, :ok) == snapshot.master_bytes
    assert ["audio/mpeg" <> _rest] = get_resp_header(download, "content-type")
  end

  # A valid sparse AAC master: the trailing zero makes it too large for the
  # whole-book byte gate while the MOV duration stays short, which is exactly
  # the case marked delivery is allowed to handle by generating bounded parts.
  defp sparse_marked_fixture(tmp_dir, opts \\ []) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(tmp_dir, "sparse-input-#{System.unique_integer([:positive])}")

    fixture =
      DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root, nil,
        extension: "m4a",
        codec: "aac"
      )

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    assert {:ok, _mark} =
             Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
               private_arguments: %{storage_root: fixture.storage_root}
             )

    if Keyword.get(opts, :sparse?, true) do
      make_sparse_oversize(Path.join(fixture.storage_root, fixture.master_path))
    end

    fixture
  end

  defp make_sparse_oversize(path) do
    File.open!(path, [:read, :write, :raw], fn file ->
      :ok = :file.pwrite(file, 100_000_000, <<0>>)
    end)
  end

  # ---- Append UI helpers ----

  # The ordered-response controlled provider for append page flows. The
  # registration is process-local, and the LiveView channel reaches it
  # through its `$callers` link to the test process.
  defp stub_append_provider(responses) do
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})
    Req.Test.stub(self(), ProviderStub.plug(self(), responses))
  end

  # The full provider sequence of the happy path: the picker read, the two
  # acceptance reads, and the worker's pipeline, write and verification.
  defp append_happy_responses do
    mine = ProviderStub.list_mine_response([{@append_playlist_id, @append_playlist_title}])

    [
      mine,
      mine,
      ProviderStub.get_card_response(append_valid_card()),
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      mine,
      ProviderStub.get_card_response(append_valid_card()),
      ProviderStub.update_response(),
      ProviderStub.get_card_response(append_updated_card())
    ]
  end

  defp append_provider_kinds do
    receive do
      {:provider_request, request} -> [request.kind | append_provider_kinds()]
    after
      0 -> []
    end
  end

  # The one-chapter playlist the target starts as. The transcoded track of
  # the controlled provider lands as chapter "02" after the write.
  defp append_valid_card do
    %{
      "cardId" => @append_playlist_id,
      "title" => @append_playlist_title,
      "userId" => @append_owner_user_id,
      "content" => %{
        "chapters" => [append_first_chapter()],
        "playbackType" => "linear",
        "config" => %{"resumeTimeout" => 2_592_000}
      },
      "metadata" => %{
        "cover" => %{"imageL" => "https://card-content.example.test/cover"},
        "media" => %{"duration" => 60, "fileSize" => 480_000}
      }
    }
  end

  defp append_updated_card do
    card = append_valid_card()
    chapters = card["content"]["chapters"] ++ [append_added_chapter()]
    put_in(card, ["content", "chapters"], chapters)
  end

  defp append_first_chapter do
    %{
      "key" => "01",
      "title" => "Chapter 01",
      "tracks" => [
        %{
          "key" => "01",
          "title" => "A track",
          "trackUrl" => "yoto:#gGjBUzB6qONorFiFFe9QXV1iZmbp65-5ty6hCzIA_LQ",
          "type" => "audio",
          "duration" => 60,
          "fileSize" => 480_000,
          "channels" => "mono",
          "format" => "opus",
          "overlayLabel" => "1",
          "display" => nil,
          "ambient" => nil
        }
      ],
      "display" => %{"icon16x16" => nil},
      "duration" => 60,
      "fileSize" => 480_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  defp append_added_chapter do
    %{
      "key" => "02",
      "title" => "The added book",
      "tracks" => [
        %{
          "key" => "01",
          "title" => "The added book",
          "trackUrl" => "yoto:#" <> ProviderStub.transcoded_hash(),
          "type" => "audio",
          "duration" => 59.5,
          "fileSize" => 1_536_000,
          "channels" => "stereo",
          "format" => "aac",
          "overlayLabel" => "1",
          "display" => nil,
          "ambient" => nil
        }
      ],
      "display" => %{"icon16x16" => nil},
      "duration" => 59.5,
      "fileSize" => 1_536_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end
end
