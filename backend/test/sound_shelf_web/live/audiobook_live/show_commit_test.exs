defmodule SoundShelfWeb.AudiobookLive.ShowCommitTest do
  @moduledoc """
  The detail page on the real committed notification path.

  PostgreSQL only delivers `NOTIFY` after the publishing transaction
  commits, and a shared sandbox connection never commits. So these tests
  run two connections: the test's own unsandboxed connection commits the
  real job changes for real, and the connected page reads through the
  shared sandbox connection — it sees every committed change and commits
  nothing itself.

  Nothing here is pushed at the page by hand: the only thing that can
  move it is the committed change — the notification, the relay and the
  page's own re-read of the backend.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import Phoenix.ConnTest, only: [build_conn: 0]
  import PhoenixTest
  import SoundShelf.Generator

  alias Ecto.Adapters.SQL.Sandbox
  alias Oban.Job
  alias SoundShelf.Repo

  setup do
    # The page's reads run on the shared sandbox connection: it sees every
    # committed change and commits nothing itself. The shared owner comes
    # first: entering shared mode checks every earlier checkout back in,
    # so a connection claimed before it would be handed back again.
    owner = Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)

    # The test's own connection commits for real: only a real commit
    # delivers the relay's notification.
    :ok = Sandbox.checkout(Repo, sandbox: false)

    conn =
      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)

    {:ok, conn: conn}
  end

  test "the page follows a committed import lifecycle", %{conn: conn} do
    book = generate(audiobook(title: "Lifecycle Book"))

    try do
      job = job_for(book.id)

      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#import-status", text: "Queued")

      # the queue fetched the job for real: the committed change announces
      assert {:ok, {_meta, _jobs}} = fetch_jobs()
      assert Repo.get!(Job, job.id).state == "executing"

      assert_has(session, "#import-status", text: "Working", timeout: 5_000)

      # the attempt snoozed: the job waits for its next one
      assert :ok = Oban.Engine.snooze_job(Oban.config(), Repo.get!(Job, job.id), 60)
      assert Repo.get!(Job, job.id).state == "scheduled"

      assert_has(session, "#import-status", text: "Waiting to retry", timeout: 5_000)

      # the scheduled job was cancelled: the queue no longer owns it
      assert :ok = Oban.cancel_job(Oban, job.id)
      assert Repo.get!(Job, job.id).state == "cancelled"

      assert_has(session, "#import-status", text: "Needs attention", timeout: 5_000)
    after
      cleanup(book.id)
    end
  end

  test "the page follows committed administrative transitions", %{conn: conn} do
    book = generate(audiobook(title: "Administered Book"))

    try do
      job = job_for(book.id)

      session = visit(conn, "/audiobooks/#{book.id}")
      assert_has(session, "#import-status", text: "Queued")

      # cancelled while it waited
      assert :ok = Oban.cancel_job(Oban, job.id)
      assert Repo.get!(Job, job.id).state == "cancelled"

      assert_has(session, "#import-status", text: "Needs attention", timeout: 5_000)

      # retried by an administrator: the queue owns it again
      assert :ok = Oban.retry_job(Oban, job.id)
      assert Repo.get!(Job, job.id).state == "available"

      assert_has(session, "#import-status", text: "Queued", timeout: 5_000)

      # deleted entirely: the row is gone, but its announcement arrived
      assert :ok = Oban.delete_job(Oban, job.id)
      assert Repo.get(Job, job.id) == nil

      assert_has(session, "#import-status", text: "Needs attention", timeout: 5_000)
    after
      cleanup(book.id)
    end
  end

  # A real engine fetch of the imports queue: the same call the queue
  # producer makes. Only this test's jobs are visible to it.
  defp fetch_jobs do
    conf = Oban.config()
    {:ok, meta} = Oban.Engines.Basic.init(conf, queue: "imports", limit: 10)

    Oban.Engine.fetch_jobs(conf, meta, %{})
  end

  # The committed job of one audiobook, owned by the imports queue.
  defp job_for(audiobook_id) do
    Job |> where([job], job.args["audiobook_id"] == ^audiobook_id) |> Repo.one!()
  end

  # Deletes the rows this test committed.
  defp cleanup(audiobook_id) do
    Job |> where([job], job.args["audiobook_id"] == ^audiobook_id) |> Repo.delete_all()

    SoundShelf.Library.Audiobook
    |> where([audiobook], audiobook.id == ^audiobook_id)
    |> Repo.delete_all()

    :ok
  end
end
