defmodule SoundShelf.Library.ExecutionStatusTest do
  @moduledoc """
  The transient execution status of one audiobook's import.

  The status is read from the audiobook's own state and from the import job
  the queue currently owns. A terminal audiobook reports its own state, an
  active job reports what the queue is doing, and an audiobook without an
  active job reports that no import runs. A stale activity never reports a
  running import.
  """

  use SoundShelf.DataCase, async: true

  import Ecto.Query
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook.Actions.ExecutionStatus
  alias SoundShelf.Library.ImportProgress
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.Repo

  @master_path "A. Writer/The Long Book/The Long Book.m4a"

  # The fixed internal error of the import path.
  @internal_error "The import failed with an unexpected error."

  # A raw diagnostic that a caller stored on the record.
  @raw_error "/private/tmp/book/source.mp3: invalid data"

  # The states the queue still owns.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  test "a ready audiobook reports its own state" do
    audiobook = generate(audiobook())

    {:ok, ready} =
      Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

    assert_no_oban_queries(fn ->
      assert {:ok, status} = Library.execution_status(ready.id)
      assert status.status == :ready
      assert status.activity == nil
      assert status.last_error == nil
    end)
  end

  test "a failed audiobook reports its own state and its bounded error" do
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    assert_no_oban_queries(fn ->
      assert {:ok, status} = Library.execution_status(failed.id)
      assert status.status == :failed
      assert status.last_error == "The import ran out of time."
    end)
  end

  test "a failed audiobook never reports a raw diagnostic" do
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: @raw_error})

    assert {:ok, status} = Library.execution_status(failed.id)
    assert status.status == :failed
    assert status.last_error == @internal_error
  end

  test "a processing audiobook never reports a raw diagnostic of a failed attempt" do
    audiobook = generate(audiobook())

    {:ok, _record} =
      Library.record_attempt_error(audiobook, %{}, private_arguments: %{last_error: @raw_error})

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :queued
    assert status.last_error == @internal_error
  end

  test "an available import job reports a queued audiobook" do
    audiobook = generate(audiobook())

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :queued
    assert status.activity == nil
  end

  test "an executing import job reports the matching recorded stage as its activity" do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, attempted_at)

    {:ok, _record} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :encoding,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: attempted_at
        }
      )

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
    assert status.activity == :preparing
  end

  test "untied legacy activity is never reported as the activity of an executing attempt" do
    audiobook = generate(audiobook())

    {:ok, _record} =
      Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

    executing(audiobook.id)

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
    assert status.activity == nil
  end

  test "an executing import job without an activity reports a running audiobook" do
    audiobook = generate(audiobook())

    executing(audiobook.id)

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
    assert status.activity == nil
  end

  test "a retryable import job reports a retry wait" do
    audiobook = generate(audiobook())

    state(audiobook.id, "retryable")

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :retry_wait
    assert status.activity == nil
  end

  test "a scheduled import job reports a retry wait" do
    audiobook = generate(audiobook())

    state(audiobook.id, "scheduled")

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :retry_wait
    assert status.activity == nil
  end

  test "a suspended import job reports that no import runs" do
    audiobook = generate(audiobook())

    state(audiobook.id, "suspended")

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :not_running
    assert status.activity == nil
  end

  test "an active import job wins over a finished one" do
    audiobook = generate(audiobook())

    # a finished import of the same audiobook is history, not the work
    finished = insert_finished_job(audiobook.id)

    assert finished.state == "completed"
    assert state(audiobook.id, "executing") == 1

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
  end

  test "a processing audiobook without an active job reports that no import runs" do
    audiobook = generate(audiobook())

    # the activity of an attempt that is over does not report a running import
    {:ok, _record} =
      Library.record_activity(audiobook, %{}, private_arguments: %{activity: :verifying})

    finished(audiobook.id)

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :not_running
    assert status.activity == nil
  end

  test "a pruned job history reports that no import runs" do
    audiobook = generate(audiobook())

    {:ok, _record} =
      Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook.id)
    |> Repo.delete_all()

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :not_running
    assert status.activity == nil
  end

  test "projects supplied records with one query bounded to their processing IDs" do
    visible = generate(audiobook(title: "Visible Processing"))
    ready = generate(audiobook(title: "Visible Ready"))
    _not_supplied = generate(audiobook(title: "Not Supplied"))

    {:ok, ready} = Library.mark_ready(ready, %{}, private_arguments: %{master_path: @master_path})

    {statuses, queries} =
      capture_oban_queries(fn -> ExecutionStatus.for_records([visible, ready]) end)

    assert Enum.map(statuses, & &1.status) == [:queued, :ready]
    assert [{query, params}] = queries
    assert query =~ "DISTINCT ON"
    assert id_params(params) == [visible.id]
  end

  test "projects more than 50 supplied records in input order with one bounded query" do
    head = for _index <- 1..32, do: generate(audiobook())
    tail = for _index <- 1..31, do: generate(audiobook())
    ready = generate(audiobook())
    failed = generate(audiobook())

    {:ok, ready} =
      Library.mark_ready(ready, %{}, private_arguments: %{master_path: @master_path})

    {:ok, failed} =
      Library.mark_failed(failed, %{}, private_arguments: %{last_error: "The import ran out of time."})

    records = head ++ [ready] ++ tail ++ [failed]

    {statuses, queries} = capture_oban_queries(fn -> ExecutionStatus.for_records(records) end)

    expected =
      List.duplicate(:queued, 32) ++ [:ready] ++ List.duplicate(:queued, 31) ++ [:failed]

    assert Enum.map(statuses, & &1.status) == expected

    assert [{query, params}] = queries
    assert query =~ "DISTINCT ON"

    expected_ids =
      [head, tail]
      |> Enum.concat()
      |> Enum.map(& &1.id)
      |> Enum.sort()

    queried_ids =
      params
      |> id_params()
      |> Enum.sort()

    assert queried_ids == expected_ids
  end

  test "an empty record list issues no job query" do
    assert_no_oban_queries(fn ->
      assert ExecutionStatus.for_records([]) == []
    end)
  end

  test "records without a processing audiobook issue no job query" do
    ready = generate(audiobook())
    failed = generate(audiobook())

    {:ok, ready} =
      Library.mark_ready(ready, %{}, private_arguments: %{master_path: @master_path})

    {:ok, failed} =
      Library.mark_failed(failed, %{}, private_arguments: %{last_error: "The import ran out of time."})

    assert_no_oban_queries(fn ->
      statuses = ExecutionStatus.for_records([ready, failed])
      assert Enum.map(statuses, & &1.status) == [:ready, :failed]
    end)
  end

  test "detailed progress of a fresh queued job carries only its queue facts" do
    audiobook = generate(audiobook())
    job = import_job(audiobook.id)

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :queued,
             last_error: nil,
             stage: nil,
             timestamp: DateTime.to_iso8601(job.inserted_at),
             context: :queued,
             ffmpeg: nil
           }
  end

  test "detailed running progress shows the matching observation with only safe facts" do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, attempted_at)

    {:ok, observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :checking_candidate,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: attempted_at
        }
      )

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :running,
             last_error: nil,
             stage: :checking_candidate,
             timestamp: observed.import_stage["reached_at"],
             context: :last_recorded,
             ffmpeg: nil
           }

    refute inspect(progress) =~ "job_id"
    refute inspect(progress) =~ "attempted_at"
  end

  test "a newly claimed attempt immediately hides the prior attempt's observation" do
    audiobook = generate(audiobook())
    first_attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, first_attempted_at)

    {:ok, _record} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :encoding,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: first_attempted_at
        }
      )

    next_attempted_at = DateTime.add(first_attempted_at, 5, :second)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [attempt: job.attempt + 1, attempted_at: next_attempted_at])

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.activity == nil

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :running,
             last_error: nil,
             stage: nil,
             timestamp: DateTime.to_iso8601(next_attempted_at),
             context: :started,
             ffmpeg: nil
           }
  end

  test "a retry wait can show the last recorded stage of the waiting attempt" do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, attempted_at)

    {:ok, observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :publishing,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: attempted_at
        }
      )

    state(audiobook.id, "retryable")

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :retry_wait,
             last_error: nil,
             stage: :publishing,
             timestamp: observed.import_stage["reached_at"],
             context: :before_retry,
             ffmpeg: nil
           }
  end

  test "a suspended job keeps a valid observation only as no-work history" do
    audiobook = generate(audiobook())
    attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, attempted_at)

    {:ok, observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :checking_published,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: attempted_at
        }
      )

    state(audiobook.id, "suspended")

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :not_running,
             last_error: nil,
             stage: :checking_published,
             timestamp: observed.import_stage["reached_at"],
             context: :no_work_history,
             ffmpeg: nil
           }
  end

  test "a pruned job keeps valid history while malformed history is absent" do
    audiobook = generate(audiobook())
    malformed = generate(audiobook(title: "Malformed History"))
    attempted_at = DateTime.utc_now(:microsecond)
    job = claim_executing(audiobook.id, attempted_at)

    {:ok, observed} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :preparing,
          job_id: job.id,
          attempt: job.attempt,
          attempted_at: attempted_at
        }
      )

    Oban.Job
    |> where([row], row.args["audiobook_id"] == ^audiobook.id)
    |> Repo.delete_all()

    replace_import_stage(malformed, %{"stage" => "encoding", "job_id" => "wrong"})

    Oban.Job
    |> where([row], row.args["audiobook_id"] == ^malformed.id)
    |> Repo.delete_all()

    assert {:ok, progress} = Library.import_progress(audiobook.id)
    assert progress.status == :not_running
    assert progress.stage == :preparing
    assert progress.timestamp == observed.import_stage["reached_at"]
    assert progress.context == :no_work_history

    assert {:ok, malformed_progress} = Library.import_progress(malformed.id)

    assert malformed_progress == %{
             status: :not_running,
             last_error: nil,
             stage: nil,
             timestamp: nil,
             context: nil,
             ffmpeg: nil
           }
  end

  test "a different active job never adopts another job's observation" do
    audiobook = generate(audiobook())
    first_attempted_at = DateTime.utc_now(:microsecond)
    first_job = claim_executing(audiobook.id, first_attempted_at)

    {:ok, _record} =
      Library.record_import_stage(audiobook, %{},
        private_arguments: %{
          stage: :encoding,
          job_id: first_job.id,
          attempt: first_job.attempt,
          attempted_at: first_attempted_at
        }
      )

    next_attempted_at = DateTime.add(first_attempted_at, 5, :second)

    newer_job =
      ImportWorker.new(%{"audiobook_id" => audiobook.id},
        state: "executing",
        attempt: 1,
        attempted_at: next_attempted_at,
        unique: false
      )

    {:ok, newer_job} = Oban.insert(newer_job)
    assert newer_job.id > first_job.id

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
    assert status.activity == nil

    assert {:ok, progress} = Library.import_progress(audiobook.id)

    assert progress == %{
             status: :running,
             last_error: nil,
             stage: nil,
             timestamp: DateTime.to_iso8601(next_attempted_at),
             context: :started,
             ffmpeg: nil
           }
  end

  test "wrong or missing snapshot fields are absent rather than history" do
    audiobook = generate(audiobook())

    Oban.Job
    |> where([row], row.args["audiobook_id"] == ^audiobook.id)
    |> Repo.delete_all()

    now = DateTime.utc_now(:microsecond)
    valid_time = DateTime.to_iso8601(now)

    base = %{
      "stage" => "encoding",
      "job_id" => 42,
      "attempt" => 1,
      "attempted_at" => valid_time,
      "reached_at" => valid_time
    }

    malformed = [
      %{base | "stage" => "uploading"},
      Map.delete(base, "reached_at"),
      %{base | "reached_at" => "2026-01-01 12:00:00"},
      %{base | "job_id" => -1},
      %{base | "attempt" => "1"}
    ]

    for snapshot <- malformed do
      replace_import_stage(audiobook, snapshot)

      assert {:ok, progress} = Library.import_progress(audiobook.id)

      assert progress == %{
               status: :not_running,
               last_error: nil,
               stage: nil,
               timestamp: nil,
               context: nil,
               ffmpeg: nil
             }
    end
  end

  test "terminal progress uses the finish time and no active stage" do
    audiobook = generate(audiobook())

    {:ok, ready} =
      Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

    assert {:ok, progress} = Library.import_progress(ready.id)

    assert progress == %{
             status: :ready,
             last_error: nil,
             stage: nil,
             timestamp: DateTime.to_iso8601(ready.import_finished_at),
             context: :finished,
             ffmpeg: nil
           }
  end

  test "an unknown audiobook is not found" do
    assert {:error, error} = Library.execution_status(Ash.UUIDv7.generate())
    assert %Ash.Error.Invalid{} = error
  end

  test "the status never carries the job arguments, a job error or a path" do
    audiobook = generate(audiobook())

    job = import_job(audiobook.id)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(
      set: [
        errors: [
          %{
            "at" => "private/tmp/book/source.mp3",
            "error" => "/private/tmp/book/source.mp3: invalid data"
          }
        ]
      ]
    )

    assert {:ok, status} = Library.execution_status(audiobook.id)

    assert status |> Map.from_struct() |> Map.keys() |> Enum.sort() ==
             [:activity, :last_error, :status]

    refute inspect(status) =~ "source.mp3"
    refute inspect(status) =~ "invalid data"
  end

  test "the import progress carries only safe detail fields without a position" do
    audiobook = generate(audiobook())

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :queued
    assert detail.last_error == nil
    assert detail.ffmpeg == nil

    assert detail |> Map.keys() |> Enum.sort() ==
             [:context, :ffmpeg, :last_error, :stage, :status, :timestamp]
  end

  test "the import progress projects the live position of the exact executing attempt" do
    audiobook = generate(audiobook())
    job = executing_job(audiobook.id)
    runner = owner()
    worker = owner()

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}
    ImportProgress.advance(key, :encode, 1_234_000, runner, worker)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :running
    assert detail.ffmpeg == %{pass: :encode, position_us: 1_234_000}

    stop_owner(runner)
    stop_owner(worker)
  end

  test "the import progress matches nothing but the exact attempt identity" do
    audiobook = generate(audiobook())
    job = executing_job(audiobook.id)
    runner = owner()
    worker = owner()

    base = {audiobook.id, job.id, job.attempt, job.attempted_at}

    for mismatched <- [
          {Ash.UUIDv7.generate(), job.id, job.attempt, job.attempted_at},
          {audiobook.id, job.id + 1, job.attempt, job.attempted_at},
          {audiobook.id, job.id, job.attempt + 1, job.attempted_at},
          {audiobook.id, job.id, job.attempt, DateTime.utc_now()}
        ] do
      ImportProgress.advance(mismatched, :encode, 1_000_000, runner, worker)
      assert {:ok, detail} = Library.import_progress(audiobook.id)
      assert detail.ffmpeg == nil
    end

    ImportProgress.advance(base, :encode, 1_000_000, runner, worker)
    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.ffmpeg == %{pass: :encode, position_us: 1_000_000}

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a new attempt of the same job starts without the position of the old one" do
    audiobook = generate(audiobook())
    runner = owner()
    worker = owner()

    # the first attempt executed and reported its position
    first = executing_job(audiobook.id, 1)
    first_key = {audiobook.id, first.id, first.attempt, first.attempted_at}
    ImportProgress.advance(first_key, :encode, 1_000_000, runner, worker)

    # the job waits for its retry and then executes again as a new attempt
    state(audiobook.id, "retryable")

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :retry_wait
    assert detail.ffmpeg == nil

    second = executing_job(audiobook.id, 2)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :running
    assert detail.ffmpeg == nil

    # the new attempt reports its own position
    second_key = {audiobook.id, second.id, second.attempt, second.attempted_at}
    ImportProgress.advance(second_key, :measure_source, 40_000, runner, worker)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.ffmpeg == %{pass: :measure_source, position_us: 40_000}

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a manual retry with a new job never shows the position of the old job" do
    audiobook = generate(audiobook())
    runner = owner()
    worker = owner()

    old = executing_job(audiobook.id, 1)
    old_key = {audiobook.id, old.id, old.attempt, old.attempted_at}
    ImportProgress.advance(old_key, :encode, 1_000_000, runner, worker)

    # the manual retry supersedes the old job with a fresh one
    state(audiobook.id, "completed")

    replacement =
      ImportWorker.new(%{"audiobook_id" => audiobook.id}, unique: false)

    {:ok, replacement} = Oban.insert(replacement)
    execute(replacement.id, 1)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :running
    assert detail.ffmpeg == nil

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a job the queue no longer owns never shows its lingering position" do
    audiobook = generate(audiobook())
    job = executing_job(audiobook.id)
    runner = owner()
    worker = owner()

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}
    ImportProgress.advance(key, :encode, 1_000_000, runner, worker)

    # The queue's ownership ended while the record still says processing:
    # there is no active job to key the snapshot against.
    state(audiobook.id, "completed")

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :not_running
    assert detail.ffmpeg == nil

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a terminal record never shows a position of its lingering executing job" do
    audiobook = generate(audiobook())
    job = executing_job(audiobook.id)
    runner = owner()
    worker = owner()

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}
    ImportProgress.advance(key, :encode, 1_000_000, runner, worker)

    {:ok, _ready} =
      Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.status == :ready
    assert detail.ffmpeg == nil

    stop_owner(runner)
    stop_owner(worker)
  end

  test "a dead runner or worker never shows a position" do
    audiobook = generate(audiobook())
    job = executing_job(audiobook.id)
    runner = owner()
    worker = owner()

    key = {audiobook.id, job.id, job.attempt, job.attempted_at}
    ImportProgress.advance(key, :encode, 1_000_000, runner, worker)

    stop_owner(runner)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.ffmpeg == nil

    runner = owner()
    ImportProgress.advance(key, :encode, 1_000_000, runner, worker)
    stop_owner(worker)

    assert {:ok, detail} = Library.import_progress(audiobook.id)
    assert detail.ffmpeg == nil

    stop_owner(runner)
  end

  test "an unknown audiobook has no import progress" do
    assert {:error, error} = Library.import_progress(Ash.UUIDv7.generate())
    assert %Ash.Error.Invalid{} = error
  end

  # A live owner process with a controlled lifetime.
  defp owner do
    spawn(fn -> Process.sleep(30_000) end)
  end

  defp stop_owner(pid) do
    if Process.alive?(pid), do: Process.exit(pid, :kill)
  end

  # The active import job of an audiobook as the queue executes it: the
  # executing state with its attempt and attempt time, reloaded as the
  # queue would hold it.
  defp executing_job(audiobook_id, attempt \\ 1) do
    job = import_job(audiobook_id)
    execute(job.id, attempt)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.one!()
  end

  defp execute(job_id, attempt) do
    attempted_at = DateTime.utc_now()

    {1, _result} =
      Oban.Job
      |> where([row], row.id == ^job_id)
      |> Repo.update_all(set: [state: "executing", attempt: attempt, attempted_at: attempted_at])

    :ok
  end

  # Runs fun and returns its result together with every oban_jobs query it
  # issued, in the order the queries ran.
  defp capture_oban_queries(fun) do
    owner = self()
    handler = "status-query-#{System.unique_integer([:positive])}"
    event = Repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, owner ->
          if self() == owner and String.contains?(metadata.query, "oban_jobs") do
            send(owner, {:oban_query, metadata.query, metadata.params})
          end
        end,
        owner
      )

    try do
      result = fun.()
      {result, collect_oban_queries([])}
    after
      :telemetry.detach(handler)
    end
  end

  defp collect_oban_queries(queries) do
    receive do
      {:oban_query, query, params} -> collect_oban_queries([{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  # The bound audiobook IDs of an active-job query: the parameter that is a
  # list of UUIDs.
  defp id_params(params) do
    Enum.find(params, fn
      param when is_list(param) -> Enum.all?(param, &uuid?/1)
      _param -> false
    end)
  end

  defp uuid?(value), do: is_binary(value) and match?({:ok, _}, Ecto.UUID.cast(value))

  defp assert_no_oban_queries(fun) do
    owner = self()
    handler = "terminal-status-query-#{System.unique_integer([:positive])}"
    event = Repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, owner ->
          if self() == owner and String.contains?(metadata.query, "oban_jobs") do
            send(owner, :unexpected_oban_query)
          end
        end,
        owner
      )

    try do
      fun.()
      refute_receive :unexpected_oban_query
    after
      :telemetry.detach(handler)
    end
  end

  # The job of an audiobook, as the queue holds it.
  defp import_job(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
  end

  # The state of the job the queue still owns for an audiobook.
  defp state(audiobook_id, job_state) do
    {count, _result} =
      Oban.Job
      |> where([job], job.args["audiobook_id"] == ^audiobook_id and job.state in ^@active_states)
      |> Repo.update_all(set: [state: job_state])

    count
  end

  defp executing(audiobook_id), do: state(audiobook_id, "executing")

  # The executing claim of an import job, with the exact persisted attempt
  # data Oban owns when a worker is running it.
  defp claim_executing(audiobook_id, attempted_at) do
    job = import_job(audiobook_id)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [state: "executing", attempt: 1, attempted_at: attempted_at])

    import_job(audiobook_id)
  end

  defp replace_import_stage(audiobook, snapshot) do
    Repo.query!("UPDATE audiobooks SET import_stage = $1::jsonb WHERE id = $2", [
      snapshot,
      Ecto.UUID.dump!(audiobook.id)
    ])
  end

  # The job of an audiobook is over, so the queue does not own it any more.
  defp finished(audiobook_id), do: state(audiobook_id, "completed")

  # A finished import of an audiobook, as the history keeps it. The
  # fabricated row is history beside an active job, never a real enqueue,
  # so it skips the worker's own uniqueness.
  defp insert_finished_job(audiobook_id) do
    job =
      ImportWorker.new(%{"audiobook_id" => audiobook_id},
        state: "completed",
        completed_at: DateTime.utc_now(),
        unique: false
      )

    {:ok, job} = Oban.insert(job)
    job
  end
end
