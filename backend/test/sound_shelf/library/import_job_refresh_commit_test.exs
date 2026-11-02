defmodule SoundShelf.Library.ImportJobRefreshCommitTest do
  @moduledoc """
  Committed proof of the refresh relay's delivery contract.

  PostgreSQL only delivers `NOTIFY` after the publishing transaction
  commits, so these tests run outside the sandbox: the audiobook and its
  job are real committed rows and the operations commit for real. The
  notifications the relay publishes through the configured Oban notifier
  must reach the refresh topics — and only after their commit. A change
  that rolls back announces nothing.

  Each test deletes its rows again in its own process — the checked-out
  connection lives there — so the group leaves no committed rows behind.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import SoundShelf.Generator

  alias Ecto.Adapters.SQL.Sandbox
  alias Oban.Job
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.Notifications
  alias SoundShelf.Repo

  setup do
    # a real connection outside the sandbox, so changes commit for real
    :ok = Sandbox.checkout(Repo, sandbox: false)
  end

  test "a committed job change announces the audiobook on both refresh topics" do
    book = committed_book()

    try do
      job = job_for(book.id)

      :ok = Notifications.subscribe_audiobook(book.id)

      assert :ok = Oban.cancel_job(Oban, job.id)

      book_topic = Notifications.audiobook_topic(book.id)
      library_topic = Notifications.library_topic()

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^book_topic,
                       event: "import_refresh",
                       payload: %{audiobook_id: book_id}
                     },
                     5_000

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^library_topic,
                       event: "import_refresh",
                       payload: %{audiobook_id: ^book_id}
                     },
                     5_000

      assert book_id == book.id
    after
      cleanup(book.id)
    end
  end

  test "the hint is delivered after the commit, never inside the transaction" do
    book = committed_book()

    try do
      job = job_for(book.id)
      book_id = book.id

      :ok = Notifications.subscribe_audiobook(book.id)

      assert {:ok, :deleted} =
               Repo.transaction(fn ->
                 assert :ok = Oban.delete_job(Oban, job.id)

                 # the notification cannot exist yet: the transaction has
                 # not committed, so Postgres has not delivered it
                 refute_receive %Phoenix.Socket.Broadcast{event: "import_refresh"}, 300

                 :deleted
               end)

      assert_receive %Phoenix.Socket.Broadcast{
                       event: "import_refresh",
                       payload: %{audiobook_id: ^book_id}
                     },
                     5_000

      assert Repo.get(Job, job.id) == nil
    after
      cleanup(book.id)
    end
  end

  test "a rolled-back change announces nothing" do
    book = committed_book()

    try do
      job = job_for(book.id)

      :ok = Notifications.subscribe_audiobook(book.id)

      assert {:error, :aborted} =
               Repo.transaction(fn ->
                 assert :ok = Oban.delete_job(Oban, job.id)
                 Repo.rollback(:aborted)
               end)

      # the delete happened inside the transaction but rolled back: the
      # row exists again and no notification was ever delivered
      assert Repo.get(Job, job.id) != nil
      refute_receive %Phoenix.Socket.Broadcast{event: "import_refresh"}, 500
    after
      cleanup(book.id)
    end
  end

  test "a change to another audiobook does not announce this one" do
    book = committed_book(title: "Subscribed Book")
    other = committed_book(title: "Other Book")

    try do
      other_job = job_for(other.id)
      book_id = book.id

      :ok = Notifications.subscribe_audiobook(book.id)
      :ok = Notifications.subscribe_audiobook(other.id)

      assert :ok = Oban.cancel_job(Oban, other_job.id)

      # the other audiobook is announced on its own topic, but this
      # book's topic stays silent
      other_topic = Notifications.audiobook_topic(other.id)

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^other_topic,
                       event: "import_refresh",
                       payload: %{audiobook_id: other_id}
                     },
                     5_000

      assert other_id == other.id

      refute_receive %Phoenix.Socket.Broadcast{
                       event: "import_refresh",
                       payload: %{audiobook_id: ^book_id}
                     },
                     300
    after
      cleanup(book.id)
      cleanup(other.id)
    end
  end

  # Generates a committed audiobook with its committed job and consumes the
  # library-topic hint of the import insert itself, so each test only
  # observes the change it performs. The insert's hint arriving at all is
  # part of the proof: the relay already announced a real committed insert.
  defp committed_book(attrs \\ []) do
    :ok = Notifications.subscribe_library()
    book = generate(audiobook(attrs))

    try do
      library_topic = Notifications.library_topic()

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: ^library_topic,
                       event: "import_refresh",
                       payload: %{audiobook_id: book_id}
                     },
                     5_000

      assert book_id == book.id
    rescue
      exception ->
        cleanup(book.id)
        reraise exception, __STACKTRACE__
    end

    book
  end

  # The committed job of one audiobook, owned by the imports queue.
  defp job_for(audiobook_id) do
    Job |> where([job], job.args["audiobook_id"] == ^audiobook_id) |> Repo.one!()
  end

  # Deletes the rows this test committed.
  defp cleanup(audiobook_id) do
    Job |> where([job], job.args["audiobook_id"] == ^audiobook_id) |> Repo.delete_all()
    Audiobook |> where([audiobook], audiobook.id == ^audiobook_id) |> Repo.delete_all()
    :ok
  end
end
