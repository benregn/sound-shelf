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

  test "an executing import job with an activity reports a running audiobook" do
    audiobook = generate(audiobook())

    {:ok, _record} =
      Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

    executing(audiobook.id)

    assert {:ok, status} = Library.execution_status(audiobook.id)
    assert status.status == :running
    assert status.activity == :preparing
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

  test "projects a visible page with one query bounded to its processing IDs" do
    visible = generate(audiobook(title: "Visible Processing"))
    ready = generate(audiobook(title: "Visible Ready"))
    _not_visible = generate(audiobook(title: "Outside Page"))

    {:ok, ready} = Library.mark_ready(ready, %{}, private_arguments: %{master_path: @master_path})

    owner = self()
    handler = "library-status-query-#{System.unique_integer([:positive])}"
    event = Repo.config()[:telemetry_prefix] ++ [:query]

    :ok =
      :telemetry.attach(
        handler,
        event,
        fn _event, _measurements, metadata, owner ->
          if self() == owner and String.contains?(metadata.query, "oban_jobs") do
            send(owner, {:visible_status_query, metadata.query, metadata.params})
          end
        end,
        owner
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    statuses = ExecutionStatus.for_page([visible, ready])

    assert Enum.map(statuses, & &1.status) == [:queued, :ready]
    assert_receive {:visible_status_query, query, params}
    assert query =~ "DISTINCT ON"
    assert inspect(params) =~ visible.id
    refute_receive {:visible_status_query, _, _}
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

  # The job of an audiobook is over, so the queue does not own it any more.
  defp finished(audiobook_id), do: state(audiobook_id, "completed")

  # A finished import of an audiobook, as the history keeps it. The
  # fabricated row is history beside an active job, never a real enqueue,
  # so it skips the worker's own uniqueness.
  defp insert_finished_job(audiobook_id) do
    job =
      SoundShelf.Library.ImportWorker.new(%{"audiobook_id" => audiobook_id},
        state: "completed",
        completed_at: DateTime.utc_now(),
        unique: false
      )

    {:ok, job} = Oban.insert(job)
    job
  end
end
