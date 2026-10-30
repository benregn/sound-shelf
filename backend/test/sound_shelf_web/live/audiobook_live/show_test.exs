defmodule SoundShelfWeb.AudiobookLive.ShowTest do
  # The read-failure test alters the database schema and must run exclusively.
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

  describe "the saved audiobook detail" do
    test "shows the title, author and saved-state explanation", %{conn: conn} do
      book = generate(audiobook(title: "The Long Book", author: "A. Writer"))

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("h1", text: "The Long Book")
      |> assert_has("main", text: "A. Writer")
      |> assert_has("main", text: "state saved on the server")
      |> assert_has("main p.font-medium", text: "Processing", exact: true)
      |> assert_has("main", text: "Execution status is unavailable.")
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

    test "reflects a saved state change on reload", %{conn: conn} do
      book = generate(audiobook(title: "Changing Book"))

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("main p.font-medium", text: "Processing", exact: true)

      assert {:ok, _failed_book} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      session
      |> reload_page()
      |> assert_has("main p.font-medium", text: "Failed", exact: true)
      |> assert_has("main", text: "Audio preparation failed.")
    end
  end

  describe "saved states" do
    test "shows stale recorded activity only as the saved processing state", %{conn: conn} do
      book = generate(audiobook(title: "Stale Book"))

      assert {:ok, _updated_book} =
               Library.record_activity(book, %{}, private_arguments: %{activity: :verifying})

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("main p.font-medium", text: "Processing", exact: true)
        |> assert_has("main", text: "Execution status is unavailable.")

      refute_has(session, "main", text: "verifying")
      refute_has(session, "main", text: "Queued")
      refute_has(session, "main", text: "Stranded")
    end

    test "shows the saved ready state without exposing file references", %{conn: conn} do
      book = generate(audiobook(title: "Ready Book"))
      master = book.storage_directory <> "/master.m4a"

      assert {:ok, _ready_book} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master})

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("main p.font-medium", text: "Ready", exact: true)
        |> assert_has("main", text: "File access and actions are not part of this view.")

      refute_has(session, "main", text: book.storage_directory)
      refute_has(session, "main", text: "master.m4a")
      refute_has(session, "main", text: "upload")
      refute_has(session, "a", text: "Download")
      refute_has(session, "button", text: "Retry")
    end
  end

  describe "recorded diagnostics" do
    test "maps the recognized error to fixed safe text", %{conn: conn} do
      book = generate(audiobook(title: "Failed Book"))

      assert {:ok, _failed_book} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("main p.font-medium", text: "Failed", exact: true)
      |> assert_has("main", text: "Audio preparation failed.")
    end

    test "never echoes an arbitrary recorded error into the page", %{conn: conn} do
      raw =
        ~s|ffmpeg https://user:s3kr3t-pw@internal.example.com/input failed; dump at /home/deploy/.ssh/id_rsa|

      book = generate(audiobook(title: "Failed With Raw"))

      assert {:ok, _failed_book} =
               Library.mark_failed(book, %{}, private_arguments: %{last_error: raw})

      session =
        conn
        |> visit("/audiobooks/#{book.id}")
        |> assert_has("main p.font-medium", text: "Failed", exact: true)
        |> assert_has("main",
          text: "An audio error was recorded. Safe diagnostic details are not available in this view."
        )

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

      assert {:ok, _failed_book} = Library.mark_failed(book, %{})

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("main p.font-medium", text: "Failed", exact: true)
      |> assert_has("main", text: "No diagnostic was recorded")
      |> refute_has("main", text: "An audio error was recorded.")
    end

    test "shows a recorded error without changing the saved ready state", %{conn: conn} do
      book = generate(audiobook(title: "Ready With Error"))
      master = book.storage_directory <> "/master.m4a"

      assert {:ok, _ready_book} =
               Library.mark_ready(book, %{}, private_arguments: %{master_path: master})

      # Test-only adjustment: no action can leave an error on a ready record,
      # so set the column directly to prove the view displays it without
      # turning the saved state into a failure.
      Repo.query!("UPDATE audiobooks SET last_error = 'ffmpeg failed' WHERE id = $1", [
        Ecto.UUID.dump!(book.id)
      ])

      conn
      |> visit("/audiobooks/#{book.id}")
      |> assert_has("main p.font-medium", text: "Ready", exact: true)
      |> assert_has("main", text: "Audio preparation failed.")
      |> refute_has("main", text: "Failed")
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
end
