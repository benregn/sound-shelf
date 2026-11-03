defmodule SoundShelfWeb.AudiobookLive.IndexTest do
  # Some tests alter the database schema to exercise query failures.
  use SoundShelfWeb.ConnCase, async: false

  import PhoenixTest
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Repo

  # PhoenixTest routes through the endpoint itself; ConnCase only hands it to
  # Phoenix.ConnTest dispatches.
  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  describe "the live library list" do
    test "shows the newest audiobooks in the first response", %{conn: conn} do
      for n <- 1..3, do: generate(audiobook(title: "Saved Book #{n}"))

      conn
      |> get(~p"/audiobooks")
      |> PhoenixTest.Static.build()
      |> assert_has("h1", text: "Audiobooks")
      |> assert_has("p", text: "Current upload status and cover availability")
      |> assert_has(".cinder-list h2", text: "Saved Book 3", at: 1)
      |> assert_has(".cinder-list h2", text: "Saved Book 1", at: 3)
      |> assert_has(".cinder-list", text: "A. Writer")
      |> assert_has(".cinder-list p", text: "Queued", exact: true)
      |> refute_has(".cinder-list", text: "No audiobooks yet")
    end

    test "updates the current page after a create and an audiobook update without reloading", %{
      conn: conn
    } do
      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list", text: "No audiobooks yet")

      book = generate(audiobook(title: "Live Book"))

      session =
        session
        |> assert_has(".cinder-list h2", text: "Live Book", timeout: 1_000)
        |> assert_has(".cinder-list p", text: "Queued", exact: true)

      set_job_state(book.id, "executing")

      assert {:ok, _record} =
               Library.record_activity(book, %{}, private_arguments: %{activity: :preparing})

      session
      |> assert_has(".cinder-list p", text: "Preparing", exact: true, timeout: 1_000)
    end

    test "lists audiobooks without filter, search, sort or selection controls", %{conn: conn} do
      generate(audiobook(title: "The Long Book"))

      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list h2", text: "The Long Book")
      |> refute_has("input")
      |> refute_has("[data-key='controls_class']")
    end

    test "orders audiobooks with equal timestamps by id, newest first", %{conn: conn} do
      books =
        for n <- 1..3, do: generate(audiobook(title: "Tied Book #{n}"))

      # Test-only adjustment: give every fixture the same timestamp so the
      # action's id tie-breaker has to order them.
      Repo.query!("UPDATE audiobooks SET inserted_at = $1", [~N[2026-01-01 00:00:00]])

      expected = books |> Enum.sort_by(& &1.id, :desc) |> Enum.map(& &1.title)

      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list h2", text: Enum.at(expected, 0), at: 1)
      |> assert_has(".cinder-list h2", text: Enum.at(expected, 1), at: 2)
      |> assert_has(".cinder-list h2", text: Enum.at(expected, 2), at: 3)
      |> refute_has("[data-key='pagination_info_class']")
    end

    test "shows live execution labels and a separate cover warning for the visible page", %{
      conn: conn
    } do
      _queued = generate(audiobook(title: "Queued Book"))
      preparing = generate(audiobook(title: "Preparing Book"))
      retry_wait = generate(audiobook(title: "Retry Wait Book"))
      attention = generate(audiobook(title: "Attention Book"))
      ready = generate(audiobook(title: "Ready Book"))
      failed = generate(audiobook(title: "Failed Book"))
      cover_available = generate(audiobook(title: "Cover Available Book"))

      assert {:ok, _record} =
               Library.record_activity(preparing, %{}, private_arguments: %{activity: :preparing})

      set_job_state(preparing.id, "executing")
      set_job_state(retry_wait.id, "retryable")
      set_job_state(attention.id, "completed")

      assert {:ok, _record} =
               Library.record_artwork_warning(attention, %{}, private_arguments: %{cover_error: "Artwork unavailable"})

      assert {:ok, _record} =
               Library.record_cover_result(cover_available, %{},
                 private_arguments: %{
                   cover_path: cover_available.storage_directory <> "/cover.jpg",
                   cover_error: nil
                 }
               )

      assert {:ok, _record} =
               Library.mark_ready(ready, %{}, private_arguments: %{master_path: master_path(ready)})

      assert {:ok, _record} =
               Library.mark_failed(failed, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list", text: "Queued")
      |> assert_has(".cinder-list", text: "Preparing")
      |> assert_has(".cinder-list", text: "Waiting to retry")
      |> assert_has(".cinder-list", text: "Needs attention")
      |> assert_has(".cinder-list", text: "Artwork warning")
      |> assert_has(".cinder-list", text: "Cover available")
      |> assert_has(".cinder-list", text: "Ready")
      |> assert_has(".cinder-list", text: "Failed")
      |> refute_has(".cinder-list", text: "Artwork unavailable")
      |> refute_has(".cinder-list", text: "ffmpeg failed")
    end

    test "shows current execution status without exposing raw diagnostics", %{conn: conn} do
      processing = generate(audiobook(title: "Processing One"))

      assert {:ok, _updated_book} =
               Library.record_activity(processing, %{}, private_arguments: %{activity: :verifying})

      ready = generate(audiobook(title: "Ready One"))

      assert {:ok, _ready_book} =
               Library.mark_ready(ready, %{}, private_arguments: %{master_path: master_path(ready)})

      failed = generate(audiobook(title: "Failed One"))

      assert {:ok, _failed_book} =
               Library.mark_failed(failed, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list h2", text: "Processing One")
      |> assert_has(".cinder-list h2", text: "Ready One")
      |> assert_has(".cinder-list h2", text: "Failed One")
      |> assert_has(".cinder-list p", text: "Queued", exact: true)
      |> assert_has(".cinder-list", text: "The import is waiting for the worker to pick it up.")
      |> assert_has(".cinder-list p", text: "Ready", exact: true)
      |> assert_has(".cinder-list", text: "The audio is prepared and can be downloaded.")
      |> assert_has(".cinder-list p", text: "Failed", exact: true)
      |> refute_has(".cinder-list", text: "verifying")
      |> refute_has(".cinder-list", text: "ffmpeg failed")
      |> refute_has(".cinder-list", text: "Processing", exact: true)
      |> refute_has(".cinder-list", text: "Retrying")
      |> refute_has(".cinder-list", text: "Stranded")
      |> refute_has("button", text: "Retry")
      |> refute_has("button", text: "Import")
      |> refute_has("a", text: "Download")
    end
  end

  describe "the library announcements" do
    test "the connected page listens to the topic of the whole library only", %{conn: conn} do
      book = generate(audiobook(title: "Announced Book"))

      session = visit(conn, "/audiobooks")

      # the connected page is subscribed to the topic of the whole library
      subscribers = Registry.lookup(SoundShelf.PubSub, Library.library_topic!())

      assert Enum.any?(subscribers, fn {pid, _meta} -> pid == session.view.pid end)

      # and to no topic of a single audiobook
      assert [] = Registry.lookup(SoundShelf.PubSub, Library.audiobook_topic!(book.id))
    end
  end

  describe "pagination" do
    test "keeps twenty audiobooks per page and moves between pages asynchronously", %{conn: conn} do
      books = for n <- 1..21, do: generate(audiobook(title: "Paged Book #{n}"))
      second_page_book = Enum.find(books, &(&1.title == "Paged Book 1"))
      terminal_book = Enum.find(books, &(&1.title == "Paged Book 21"))

      {:ok, _terminal_book} =
        Library.mark_ready(terminal_book, %{}, private_arguments: %{master_path: master_path(terminal_book)})

      set_job_state(second_page_book.id, "executing")

      assert {:ok, _record} =
               Library.record_activity(second_page_book, %{}, private_arguments: %{activity: :verifying})

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list h2", count: 20)
        |> refute_has(".cinder-list h2", text: "Paged Book 1", exact: true)
        |> assert_has("[data-key='pagination_info_class']", text: "Page 1")

      owner = self()
      handler = "page-two-status-query-#{System.unique_integer([:positive])}"
      event = Repo.config()[:telemetry_prefix] ++ [:query]

      :ok =
        :telemetry.attach(
          handler,
          event,
          fn _event, _measurements, metadata, owner ->
            if String.contains?(metadata.query, "oban_jobs") and
                 inspect(metadata.params) =~ second_page_book.id do
              send(owner, {:page_status_query, metadata})
            end
          end,
          owner
        )

      session =
        session
        |> click_button("[data-key='pagination_button_class']", "›")
        |> assert_path("/audiobooks", query_params: %{"page" => "2"}, timeout: 200)

      assert_receive {:page_status_query, %{result: {:ok, %Postgrex.Result{columns: columns, rows: rows}}}}

      :telemetry.detach(handler)
      args_index = Enum.find_index(columns, &(&1 == "args"))
      returned_ids = Enum.map(rows, &Enum.at(&1, args_index)["audiobook_id"])
      assert returned_ids == [second_page_book.id]
      refute terminal_book.id in returned_ids
      refute Enum.find(books, &(&1.title == "Paged Book 20")).id in returned_ids

      session =
        session
        |> assert_has(".cinder-list h2", text: "Paged Book 1", exact: true, timeout: 200)
        |> assert_has(".cinder-list p", text: "Verifying", exact: true)
        |> assert_has(".cinder-list h2", count: 1)
        |> assert_has("[data-key='pagination_info_class']", text: "Page 2")

      session
      |> click_button("[data-key='pagination_button_class']", "‹")
      |> assert_path("/audiobooks", query_params: %{}, timeout: 200)
      |> assert_has(".cinder-list h2", count: 20, timeout: 200)
      |> assert_has(".cinder-list h2", text: "Paged Book 21", timeout: 200)
    end

    test "restores the current page from the URL on reload", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Reloaded Book #{n}"))

      session =
        conn
        |> visit("/audiobooks?page=2")
        |> assert_has(".cinder-list h2", text: "Reloaded Book 1")
        |> assert_has(".cinder-list h2", count: 1)
        |> assert_has("[data-key='pagination_info_class']", text: "Page 2")

      session
      |> reload_page()
      |> assert_has(".cinder-list h2", text: "Reloaded Book 1", timeout: 200)
      |> assert_has("[data-key='pagination_info_class']", text: "Page 2")
    end
  end

  describe "empty and out-of-range pages" do
    test "says the library is empty when no audiobooks are saved", %{conn: conn} do
      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list", text: "No audiobooks yet")
      |> refute_has(".cinder-list", text: "No audiobooks are on this page")
      |> refute_has("a", text: "First page")
      |> refute_has("[data-key='pagination_info_class']")
    end

    test "says no audiobooks are on an out-of-range page and links to the first page", %{
      conn: conn
    } do
      generate(audiobook(title: "Lonely Book"))

      session =
        conn
        |> visit("/audiobooks?page=2")
        |> assert_has(".cinder-list", text: "No audiobooks are on this page")
        |> refute_has(".cinder-list", text: "No audiobooks yet")

      session
      |> click_link("First page")
      |> assert_has(".cinder-list h2", text: "Lonely Book")
      |> refute_has(".cinder-list", text: "No audiobooks are on this page")
    end

    test "treats malformed page input as the first page", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Guarded Book #{n}"))

      for page <- ["abc", "0", "-1", "1.5", "999999999999999999999"] do
        conn
        |> visit("/audiobooks?page=#{page}")
        |> assert_has("[data-key='pagination_info_class']", text: "Page 1")
        |> assert_has(".cinder-list h2", count: 20)
        |> refute_has(".cinder-list", text: "No audiobooks are on this page")
      end
    end

    test "caps an oversized page number and shows the empty-page message", %{conn: conn} do
      generate(audiobook(title: "Capped Book"))

      conn
      |> visit("/audiobooks?page=99999999999999999999")
      |> assert_has(".cinder-list", text: "No audiobooks are on this page")
      |> assert_has("a", text: "First page")
    end
  end

  describe "forged URL input" do
    test "ignores a requested page size", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Sized Book #{n}"))

      conn
      |> visit("/audiobooks?page_size=100")
      |> assert_has(".cinder-list h2", count: 20)
      |> refute_has(".cinder-list h2", text: "Sized Book 1", exact: true)
      |> assert_has("[data-key='pagination_info_class']", text: "Page 1")
    end

    test "ignores a requested sort", %{conn: conn} do
      _oldest = generate(audiobook(title: "Gamma"))
      _middle = generate(audiobook(title: "Alpha"))
      _newest = generate(audiobook(title: "Beta"))

      for sort <- ["title", "-title", "bogus"] do
        conn
        |> visit("/audiobooks?sort=#{sort}")
        |> assert_has(".cinder-list h2", text: "Beta", at: 1)
        |> assert_has(".cinder-list h2", text: "Alpha", at: 2)
        |> assert_has(".cinder-list h2", text: "Gamma", at: 3)
      end
    end

    test "discards structured sort input", %{conn: conn} do
      _oldest = generate(audiobook(title: "Gamma"))
      _middle = generate(audiobook(title: "Alpha"))
      _newest = generate(audiobook(title: "Beta"))

      for path <- ["/audiobooks?sort[]=title", "/audiobooks?sort[title]=asc"] do
        conn
        |> visit(path)
        |> assert_has(".cinder-list h2", text: "Beta", at: 1)
        |> assert_has(".cinder-list h2", text: "Alpha", at: 2)
        |> assert_has(".cinder-list h2", text: "Gamma", at: 3)
      end
    end

    test "ignores forged filter and search input", %{conn: conn} do
      generate(audiobook(title: "Kept One"))
      generate(audiobook(title: "Kept Two"))

      conn
      |> visit("/audiobooks?title=Missing&search=zzz")
      |> assert_has(".cinder-list h2", count: 2)
    end
  end

  describe "list and detail navigation" do
    test "links each title to its own detail page", %{conn: conn} do
      book = generate(audiobook(title: "Linked Book"))

      conn
      |> visit("/audiobooks")
      |> assert_has(
        ".cinder-list h2 a[href='/audiobooks/#{book.id}']",
        text: "Linked Book"
      )
    end

    test "navigates from the list to the detail and back", %{conn: conn} do
      book = generate(audiobook(title: "Journey Book", author: "B. Author"))

      conn
      |> visit("/audiobooks")
      |> click_link("Journey Book")
      |> assert_path("/audiobooks/#{book.id}")
      |> assert_has("h1", text: "Journey Book")
      |> assert_has("main", text: "B. Author")
      |> click_link("Back to library")
      |> assert_path("/audiobooks")
      |> assert_has(".cinder-list h2", text: "Journey Book")
    end

    test "links to the upload form and opens it", %{conn: conn} do
      conn
      |> visit("/audiobooks")
      |> assert_has("a[href='/imports/new']", text: "Upload an audiobook")
      |> click_link("Upload an audiobook")
      |> assert_path("/imports/new")
      |> assert_has("h1", text: "New import")
      |> assert_has("button[type='submit']", text: "Accept upload")
    end

    test "a stale detail link gets the normal Not Found response", %{conn: conn} do
      book = generate(audiobook(title: "Vanished Book"))

      session = conn |> visit("/audiobooks")

      # Test-only adjustment: delete the row after the list rendered so the
      # ordinary link remains but the detail read finds no record.
      Repo.query!("DELETE FROM audiobooks WHERE id = $1", [Ecto.UUID.dump!(book.id)])

      # Following a plain href dispatches a real GET; the missing record
      # raises the view's 404 exception while the response is still sent.
      assert_raise(Ash.Error.Query.NotFound, fn ->
        click_link(session, "Vanished Book")
      end)

      assert_received {_ref, {404, _headers, body}}
      assert body =~ "Not Found"
    end
  end

  describe "shared chrome" do
    test "provides landmarks, a skip link, a page title and named theme buttons", %{conn: conn} do
      generate(audiobook(title: "Chrome Book"))

      conn
      |> visit("/audiobooks")
      |> assert_has("a[href='#main']", text: "Skip to main content")
      |> assert_has("main#main")
      |> assert_has("nav[aria-label='Primary'] a[href='/']", text: "SoundShelf")
      |> assert_has("nav[aria-label='Primary'] a[href='/audiobooks']", text: "Library")
      |> assert_has("button[aria-label='System theme']")
      |> assert_has("button[aria-label='Light theme']")
      |> assert_has("button[aria-label='Dark theme']")
      |> assert_has("title", text: "Audiobooks · SoundShelf")
    end

    test "puts the pagination controls inside a labelled navigation landmark", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Navigated Book #{n}"))

      conn
      |> visit("/audiobooks")
      |> assert_has("nav[aria-label='Audiobooks'] [data-key='pagination_nav_class']")
      |> assert_has("nav[aria-label='Audiobooks'] button[title='Next page']")
    end
  end

  describe "read failures" do
    test "shows a safe message instead of raw read errors or an empty library", %{conn: conn} do
      generate(audiobook(title: "Unreachable Book"))

      # Test-only adjustment: break the read for this sandbox transaction so
      # the collection's error state, not a worker or empty data, is shown.
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN title TO title_unreadable")

      conn
      |> visit("/audiobooks")
      |> assert_has(".cinder-list", text: "The saved library could not be read.")
      |> refute_has(".cinder-list", text: "Unreachable Book")
      |> refute_has(".cinder-list", text: "No audiobooks yet")
      |> refute_has(".cinder-list", text: "No audiobooks are on this page")
      |> refute_has(".cinder-list", text: "does not exist")
      |> refute_has(".cinder-list", text: "Postgrex")
    end
  end

  defp set_job_state(audiobook_id, state) do
    Repo.query!("UPDATE oban_jobs SET state = $1 WHERE args->>'audiobook_id' = $2", [
      state,
      audiobook_id
    ])
  end

  defp master_path(book), do: book.storage_directory <> "/master.m4a"
end
