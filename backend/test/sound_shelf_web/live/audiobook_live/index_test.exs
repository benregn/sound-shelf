defmodule SoundShelfWeb.AudiobookLive.IndexTest do
  use SoundShelfWeb.ConnCase

  import PhoenixTest
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Repo

  # PhoenixTest routes through the endpoint itself; ConnCase only hands it to
  # Phoenix.ConnTest dispatches.
  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  describe "the saved library list" do
    test "shows the newest audiobooks in the first response", %{conn: conn} do
      for n <- 1..3, do: generate(audiobook(title: "Saved Book #{n}"))

      html =
        conn
        |> get("/audiobooks")
        |> html_response(200)

      assert html =~ "Audiobooks"
      assert html =~ "state saved on the server"
      assert html =~ "Saved Book 3"
      assert html =~ "Saved Book 1"
      assert html =~ "A. Writer"
      assert html =~ "Processing (saved state)"
      refute html =~ "No audiobooks yet"
    end

    test "lists audiobooks without filter, search, sort or selection controls", %{conn: conn} do
      generate(audiobook(title: "The Long Book"))

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list h2", text: "The Long Book")

      refute_has(session, "input")
      refute_has(session, "[data-key='controls_class']")
    end

    test "orders audiobooks with equal timestamps by id, newest first", %{conn: conn} do
      books =
        for n <- 1..3, do: generate(audiobook(title: "Tied Book #{n}"))

      # Test-only adjustment: give every fixture the same timestamp so the
      # action's id tie-breaker has to order them.
      Repo.query!("UPDATE audiobooks SET inserted_at = $1", [~N[2026-01-01 00:00:00]])

      expected = books |> Enum.sort_by(& &1.id, :desc) |> Enum.map(& &1.title)

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list h2", text: Enum.at(expected, 0), at: 1)
        |> assert_has(".cinder-list h2", text: Enum.at(expected, 1), at: 2)
        |> assert_has(".cinder-list h2", text: Enum.at(expected, 2), at: 3)

      refute_has(session, "[data-key='pagination_info_class']")
    end

    test "shows each saved state without claiming execution status", %{conn: conn} do
      processing = generate(audiobook(title: "Processing One"))

      assert {:ok, _} =
               Library.record_activity(processing, %{}, private_arguments: %{activity: :verifying})

      ready = generate(audiobook(title: "Ready One"))

      assert {:ok, _} =
               Library.mark_ready(ready, %{}, private_arguments: %{master_path: master_path(ready)})

      failed = generate(audiobook(title: "Failed One"))

      assert {:ok, _} =
               Library.mark_failed(failed, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list h2", text: "Processing One")
        |> assert_has(".cinder-list h2", text: "Ready One")
        |> assert_has(".cinder-list h2", text: "Failed One")
        |> assert_has(".cinder-list", text: "Processing (saved state)")
        |> assert_has(".cinder-list", text: "Execution status is unavailable.")
        |> assert_has(".cinder-list", text: "Ready (saved state)")
        |> assert_has(".cinder-list", text: "File access and actions are not part of this view.")
        |> assert_has(".cinder-list", text: "Failed (saved state)")

      refute_has(session, ".cinder-list", text: "verifying")
      refute_has(session, ".cinder-list", text: "ffmpeg failed")
      refute_has(session, ".cinder-list", text: "Queued")
      refute_has(session, ".cinder-list", text: "Retrying")
      refute_has(session, ".cinder-list", text: "Stranded")
      refute_has(session, "button", text: "Retry")
      refute_has(session, "button", text: "Import")
      refute_has(session, "a", text: "Download")
    end
  end

  describe "pagination" do
    test "keeps twenty audiobooks per page and moves between pages asynchronously", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Paged Book #{n}"))

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list h2", count: 20)
        |> refute_has(".cinder-list h2", text: "Paged Book 1", exact: true)
        |> assert_has("[data-key='pagination_info_class']", text: "Page 1")

      session =
        session
        |> click_button("[data-key='pagination_button_class']", "›")
        |> assert_path("/audiobooks", query_params: %{"page" => "2"}, timeout: 200)
        |> assert_has(".cinder-list h2", text: "Paged Book 1", exact: true, timeout: 200)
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
      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list", text: "No audiobooks yet")

      refute_has(session, ".cinder-list", text: "No audiobooks are on this page")
      refute_has(session, "a", text: "First page")
      refute_has(session, "[data-key='pagination_info_class']")
    end

    test "says no audiobooks are on an out-of-range page and links to the first page", %{
      conn: conn
    } do
      generate(audiobook(title: "Lonely Book"))

      session =
        conn
        |> visit("/audiobooks?page=2")
        |> assert_has(".cinder-list", text: "No audiobooks are on this page")

      refute_has(session, ".cinder-list", text: "No audiobooks yet")

      session =
        session
        |> click_link("First page")
        |> assert_has(".cinder-list h2", text: "Lonely Book")

      refute_has(session, ".cinder-list", text: "No audiobooks are on this page")
    end

    test "treats malformed page input as the first page", %{conn: conn} do
      for n <- 1..21, do: generate(audiobook(title: "Guarded Book #{n}"))

      for page <- ["abc", "0", "-1", "1.5", "999999999999999999999"] do
        session =
          conn
          |> visit("/audiobooks?page=#{page}")
          |> assert_has("[data-key='pagination_info_class']", text: "Page 1")
          |> assert_has(".cinder-list h2", count: 20)

        refute_has(session, ".cinder-list", text: "No audiobooks are on this page")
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

  describe "read failures" do
    test "shows a safe message instead of raw read errors or an empty library", %{conn: conn} do
      generate(audiobook(title: "Unreachable Book"))

      # Test-only adjustment: break the read for this sandbox transaction so
      # the collection's error state, not a worker or empty data, is shown.
      Repo.query!("ALTER TABLE audiobooks RENAME COLUMN title TO title_unreadable")

      session =
        conn
        |> visit("/audiobooks")
        |> assert_has(".cinder-list", text: "The saved library could not be read.")

      refute_has(session, ".cinder-list", text: "Unreachable Book")
      refute_has(session, ".cinder-list", text: "No audiobooks yet")
      refute_has(session, ".cinder-list", text: "No audiobooks are on this page")
      refute_has(session, ".cinder-list", text: "does not exist")
      refute_has(session, ".cinder-list", text: "Postgrex")
    end
  end

  defp master_path(book), do: book.storage_directory <> "/master.m4a"
end
