defmodule SoundShelfWeb.AudiobookLive.ChaptersTest do
  @moduledoc """
  The chapter helper of one audiobook.

  A ready audiobook without embedded chapters opens the helper with one
  player. Marking stores the playback position before the page acknowledges
  it, the saved starts are numbered in playback order, and unmarking removes
  one start. A reload restores exactly the saved marks. A write that fails
  is shown as failed and is never reported as saved. Books that are not
  ready, whose master cannot be served or that already have embedded
  chapters get a fixed explanation instead of the player.
  """

  use SoundShelfWeb.ConnCase, async: true

  import Ecto.Query
  import Phoenix.LiveViewTest
  import PhoenixTest
  import SoundShelf.Generator
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures

  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  # The helper runs inside the endpoint, so its books live in the configured
  # test storage root. Each test removes its book's directory afterwards.
  setup %{tmp_dir: tmp_dir} do
    storage_root = configured_storage_root()
    input_root = Path.join(tmp_dir, "input")
    File.mkdir_p!(input_root)

    {:ok, storage_root: storage_root, input_root: input_root}
  end

  describe "an eligible book" do
    test "marks starts out of order and numbers them in playback order", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> assert_has("#chapter-audio")
        |> assert_has("#chapter-marks-empty", text: "No chapter starts marked yet")

      session = mark_at(session, 9_000)
      session = mark_at(session, 1_000)

      session
      |> assert_has("#chapter-marks li", text: "Chapter 1", count: 1)
      |> assert_has("#chapter-marks li", text: "0:01", count: 1)
      |> assert_has("#chapter-marks li", text: "Chapter 2", count: 1)
      |> assert_has("#chapter-marks li", text: "0:09", count: 1)
    end

    test "unmarking removes exactly one start", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> mark_at(9_000)
        |> assert_has("#chapter-marks li", count: 2)

      [first, _second] = Library.list_chapter_marks!(ready.id)

      session
      |> within("#mark-#{first.id}", &click_button(&1, "Unmark"))
      |> assert_has("#chapter-marks li", count: 1)
      |> assert_has("#chapter-marks li", text: "Chapter 1", count: 1)
      |> assert_has("#chapter-marks li", text: "0:09", count: 1)
    end

    test "unmarking from a stale page is refused once the master has chapters", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} =
        chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> assert_has("#chapter-marks li", count: 1)

      # The page loaded while the book was chapterless still offers the
      # Unmark button, but the master has since gained embedded chapters —
      # what a finished book looks like — and editing it is over.
      embedded = MediaFixtures.decorated(input_root, "mp3", "libmp3lame", chapters: :multiple)
      File.cp!(embedded, master_path)
      File.chmod!(master_path, 0o600)

      [mark] = Library.list_chapter_marks!(ready.id)

      session
      |> within("#mark-#{mark.id}", &click_button(&1, "Unmark"))
      |> assert_has("#chapter-write-error", text: "The change could not be saved")
      |> assert_has("#chapter-marks li", count: 1)

      assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
    end

    test "a reload restores exactly the saved marks", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(9_000)
        |> mark_at(1_000)
        |> assert_has("#chapter-marks li", count: 2)

      session
      |> reload_page()
      |> assert_has("#chapter-marks li", count: 2)
      |> assert_has("#chapter-marks li", text: "0:01", count: 1)
      |> assert_has("#chapter-marks li", text: "0:09", count: 1)
    end

    test "a failed write is shown and never reported as saved", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      # The fixture is twelve seconds long, so this position is far beyond
      # its end and the library refuses the write.
      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(999_999)
      |> assert_has("#chapter-write-error", text: "The change could not be saved")
      |> assert_has("#chapter-marks-empty")
      |> refute_has("#chapter-marks li")

      assert Library.list_chapter_marks!(ready.id) == []
    end

    test "a successful write clears an earlier failure", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(999_999)
      |> assert_has("#chapter-write-error")
      |> mark_at(1_000)
      |> refute_has("#chapter-write-error")
      |> assert_has("#chapter-marks li", count: 1)
    end

    test "the player and controls are keyboard-operable native elements", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(1_000)
      |> assert_has("audio#chapter-audio[controls]")
      |> assert_has("button#mark-start-button", text: "Mark start here")
      |> assert_has("a[href='#chapter-scan-section']")
      |> assert_has("#chapter-scan-section[tabindex='-1']")
      |> assert_has("a[href='#chapter-marks-section']")
      |> assert_has("#chapter-marks-section[tabindex='-1']")
      |> assert_has("a[href='#chapter-save-section']")
      |> assert_has("#chapter-save-section[tabindex='-1']")
    end

    test "the preview route of the player is the owned inline master", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("audio#chapter-audio[src='/audiobooks/#{ready.id}/preview']")
    end
  end

  describe "quiet gap suggestions" do
    test "scanning offers the end of each quiet gap and the start of the book", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("#scan-gaps-button", text: "Scan for quiet gaps")
      |> refute_has("#chapter-suggestions")
      |> click_button("Scan for quiet gaps")
      |> assert_has("#chapter-suggestions", timeout: 10_000)
      |> assert_has("#suggestion-0", text: "0:00")
      |> assert_has("#chapter-suggestions li", count: 3)
      |> assert_has("#chapter-suggestions li", text: "0:06", count: 1)
      |> assert_has("#chapter-suggestions li", text: "0:11", count: 1)
      |> assert_has("#scan-gaps-button", text: "Scan again")
      |> refute_has("#chapter-scan-empty")
    end

    test "marking a suggestion stores exactly its position", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = gapped_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> click_button("Scan for quiet gaps")
        |> assert_has("#chapter-suggestions", timeout: 10_000)

      session
      |> within("#suggestion-0", &click_button(&1, "Mark"))
      |> assert_has("#chapter-marks li", count: 1)
      |> assert_has("#chapter-marks li", text: "0:00", count: 1)

      assert [%{position_ms: 0}] = Library.list_chapter_marks!(ready.id)

      session
      |> within("#chapter-suggestions li:nth-child(2)", &click_button(&1, "Mark"))
      |> assert_has("#chapter-marks li", count: 2)

      assert [_zero, %{position_ms: position_ms}] = Library.list_chapter_marks!(ready.id)
      assert_in_delta position_ms, 6_200, 300

      session
      |> assert_has("#chapter-suggestions li", count: 3)
      |> refute_has("#chapter-write-error")
    end

    test "a scan without quiet gaps says so and still offers the start of the book", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> click_button("Scan for quiet gaps")
      |> assert_has("#chapter-scan-empty", text: "No quiet gaps found", timeout: 10_000)
      |> assert_has("#suggestion-0", text: "0:00")
      |> assert_has("#chapter-suggestions li", count: 1)
    end

    test "the scan reports scanning while it runs", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = gapped_book(storage_root, input_root)

      session = visit(conn, "/audiobooks/#{ready.id}/chapters")

      # The scanning state is transient, but this assertion is not a race:
      # the LiveView process handles one message at a time, so the render of
      # the click event always precedes the scan result, and the scan — an
      # ffmpeg process that has not even started — cannot complete inside
      # the event's own round trip.
      # unwrap/2 keeps the session and drops the render, so the transient
      # HTML is read from the click on the session's own live view — the
      # same view PhoenixTest itself drives.
      scanning_html = render_click(session.view, "scan_gaps")

      assert scanning_html =~ "chapter-scan-scanning"

      scan_button =
        ~r/<button\b[^>]*>/
        |> Regex.scan(scanning_html)
        |> List.flatten()
        |> Enum.find(&String.contains?(&1, "scan-gaps-button"))

      assert scan_button =~ "disabled"

      session
      |> assert_has("#chapter-suggestions", timeout: 10_000)
      |> assert_has("#scan-gaps-button", text: "Scan again")
    end

    test "a scan that cannot be completed is shown as failed", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} =
        chapterless_book(storage_root, input_root)

      session = visit(conn, "/audiobooks/#{ready.id}/chapters")

      File.rm!(master_path)

      session
      |> click_button("Scan for quiet gaps")
      |> assert_has("#chapter-scan-failed", text: "could not be completed", timeout: 10_000)
      |> refute_has("#chapter-suggestions")
    end

    test "a scan that fails after it started keeps the marks and the page usable", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} =
        chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> assert_has("#chapter-marks li", count: 1)

      # The master itself is corrupted after the page loaded: the file still
      # resolves — it exists, is private and is not empty — so the scan
      # starts and only then fails inside the probe, unlike a missing master
      # that never resolves. The original is kept aside for the restore.
      backup_path = Path.join(input_root, "master-backup")
      File.cp!(master_path, backup_path)
      File.write!(master_path, "these bytes are not a media file at all, not even close")

      session
      |> click_button("Scan for quiet gaps")
      |> assert_has("#chapters-unavailable", timeout: 10_000)

      assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)

      # A failed scan wedges nothing: the master is repaired and manual
      # marking works on the same page, without a reload.
      File.cp!(backup_path, master_path)
      File.chmod!(master_path, 0o600)

      session
      |> invalidate_chapters(ready)
      |> mark_at(2_000)
      |> assert_has("#chapter-marks li", count: 2)
      |> refute_has("#chapter-write-error")

      assert [%{position_ms: 1_000}, %{position_ms: 2_000}] =
               Library.list_chapter_marks!(ready.id)
    end

    test "scanning again replaces the suggestions and never touches the marks", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(1_000)
      |> click_button("Scan for quiet gaps")
      |> assert_has("#chapter-suggestions", timeout: 10_000)
      |> assert_has("#chapter-suggestions li", count: 3)
      |> click_button("Scan again")
      |> assert_has("#chapter-suggestions li", count: 3, timeout: 10_000)
      |> assert_has("#chapter-marks li", count: 1)

      assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
    end
  end

  describe "reopening a completed scan" do
    test "a same-second in-place edit invalidates the old scan and allows a rescan", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: path} = gapped_book(storage_root, input_root)
      {_output, 0} = System.cmd("touch", ["-d", "@1700000000.1", path])
      {:ok, before} = File.lstat(path, time: :posix)
      old_scan = cached_scan(path, ready.id, positions_ms: [1_000], total: 1)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> load_cached_scan(old_scan)
        |> assert_has("#suggestion-1000")

      {:ok, file} = :file.open(path, [:read, :write, :binary, :raw])
      {:ok, <<byte>>} = :file.pread(file, before.size - 1, 1)
      :ok = :file.pwrite(file, before.size - 1, <<Bitwise.bxor(byte, 1)>>)
      :ok = :file.close(file)
      {_output, 0} = System.cmd("touch", ["-d", "@1700000000.2", path])
      {:ok, after_edit} = File.lstat(path, time: :posix)

      assert {before.inode, before.size, before.mtime} ==
               {after_edit.inode, after_edit.size, after_edit.mtime}

      refute old_scan["master_token"] == master_identity_token(path)

      session
      |> click_button("Scan again")
      |> assert_has("#chapter-scan-failed", text: "audio changed while scanning", timeout: 10_000)
      |> refute_has("#suggestion-1000")
      |> click_button("Scan again")
      |> assert_has("#chapter-suggestions", timeout: 10_000)
      |> assert_has("#chapter-scan-status", text: "Scan complete")
    end

    test "a transient unavailable master retains its scan when it returns", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: path} = gapped_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> load_cached_scan(cached_scan(path, ready.id, positions_ms: [1_000], total: 1))
        |> assert_has("#suggestion-1000")

      File.rename!(path, path <> ".temporarily-unavailable")
      session |> invalidate_chapters(ready) |> assert_has("#chapters-unavailable")
      File.rename!(path <> ".temporarily-unavailable", path)
      session |> invalidate_chapters(ready) |> assert_has("#suggestion-1000")
    end

    test "a valid cached scan is restored without scanning again", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [1_000, 6_000], total: 2))
      |> assert_has("#chapter-scan-status", text: "Reopened the last completed scan")
      |> assert_has("#chapter-suggestions li", count: 3)
      |> assert_has("#suggestion-1000", text: "0:01")
      |> assert_has("#suggestion-6000", text: "0:06")
      |> refute_has("#chapter-scan-failed")
    end

    test "a cached empty scan restores as empty success plus the book start", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [], total: 0))
      |> assert_has("#chapter-scan-empty", text: "No quiet gaps found")
      |> assert_has("#chapter-suggestions li", count: 1)
      |> assert_has("#suggestion-0", text: "0:00")
    end

    test "a cached truncated scan keeps its count separate from the book start", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [1_000], total: 2, truncated: true))
      |> assert_has("#chapter-scan-truncated", text: "Showing 1 of 2 quiet-gap suggestions")
      |> assert_has("#chapter-suggestions li", count: 2)
    end

    test "stale, malformed, oversized and out-of-range cache payloads are ignored", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)
      session = visit(conn, "/audiobooks/#{ready.id}/chapters")

      invalid_payloads = [
        cached_scan(master_path, "another-book", []),
        cached_scan(master_path, ready.id, master_token: "stale-token"),
        cached_scan(master_path, ready.id, version: 2),
        cached_scan(master_path, ready.id, positions_ms: [0]),
        cached_scan(master_path, ready.id, positions_ms: [2_000, 1_000]),
        cached_scan(master_path, ready.id, positions_ms: [1_000, 1_000]),
        cached_scan(master_path, ready.id, positions_ms: [999_999], total: 1),
        cached_scan(master_path, ready.id, positions_ms: Enum.to_list(1..151), total: 151),
        cached_scan(master_path, ready.id, positions_ms: [1_000, 6_000], total: 1),
        cached_scan(master_path, ready.id, positions_ms: [1_000], total: 1, truncated: true),
        cached_scan_without_positions(master_path, ready.id)
      ]

      session =
        Enum.reduce(invalid_payloads, session, fn payload, page ->
          load_cached_scan(page, payload)
        end)

      session
      |> refute_has("#chapter-suggestions")
      |> refute_has("#chapter-scan-failed")
      |> assert_has("#chapter-scan-status", text: "No quiet-gap scan has run yet")
    end

    test "a fresh scan wins over a cache load for the same page", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> click_button("Scan for quiet gaps")
        |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [1_000], total: 1))
        |> assert_has("#chapter-suggestions", timeout: 10_000)

      session
      |> assert_has("#chapter-scan-status", text: "Scan complete")
      |> refute_has("#suggestion-1000")
      |> assert_has("#chapter-suggestions li", count: 3)
    end

    test "a changed unprobeable master removes old suggestions without losing marks", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("Scan for quiet gaps")
        |> assert_has("#chapter-suggestions", timeout: 10_000)
        |> assert_has("#chapter-suggestions li", count: 3)

      File.write!(master_path, "these bytes are not a media file at all, not even close")

      session
      |> click_button("Scan again")
      |> assert_has("#chapters-unavailable", timeout: 10_000)
      |> refute_has("#chapter-suggestions")

      assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
    end
  end

  describe "comparing and correcting marks" do
    test "marked starts carry preview positions and draft spacing", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(1_001)
      |> mark_at(2_000)
      |> assert_has("#chapter-marks button[data-preview-ms='1001']")
      |> assert_has("#chapter-marks button[data-preview-ms='2000']")
      |> assert_has("#chapter-marks", text: "0:01.001")
      |> assert_has("#chapter-marks", text: "Draft spacing: 999 ms to the next start")
      |> assert_has("#chapter-marks", text: "Draft spacing: 10 s to the end of the book")
    end

    test "exact candidate matches are marked while close candidates stay markable", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} = gapped_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(6_000)
      |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [6_000, 6_001], total: 2))
      |> assert_has("#suggestion-6000", text: "Marked · Chapter 1")
      |> assert_has("#suggestion-6000 button[aria-disabled='true']", text: "Mark")
      |> refute_has("#suggestion-6001", text: "Marked · Chapter")
      |> assert_has("#suggestion-6001 button[phx-click='mark_start']", text: "Mark")
    end

    test "mark and unmark announcements arrive only after the stored list is read back", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> assert_has("#chapter-write-status", text: "Marked the chapter start at 0:01")

      [mark] = Library.list_chapter_marks!(ready.id)

      session
      |> within("#mark-#{mark.id}", &click_button(&1, "Unmark"))
      |> assert_has("#chapter-write-status", text: "Unmarked the chapter start at 0:01")
      |> assert_has("#chapter-marks-empty")
    end
  end

  describe "draft review rendering" do
    test "a fractional duration makes the rounded-limit mark unsaveable", %{conn: conn} do
      for codec <- ["mp3", "aac"] do
        html = render_draft_review(conn, [12_345], 12.3451, codec)

        assert element_text(html, "#save-review-invalid") =~
                 "Remove the start at 0:12.345 or mark a slightly earlier position before saving."

        refute element_exists?(html, "#save-chapters-button")
        refute element_exists?(html, "#save-preview")
      end
    end

    test "one millisecond below the rounded limit reviews the positive range and offers save", %{
      conn: conn
    } do
      html = render_draft_review(conn, [12_344], 12.3451, "mp3")

      assert element_text(html, "#save-preview") =~ "0:12.344 → 0:12.345"
      assert element_exists?(html, "#save-chapters-button")
    end

    test "long times keep hours and milliseconds distinct", %{conn: conn} do
      html = render_draft_review(conn, [3_723_456], 4_000.0, "mp3")

      assert element_text(html, "#save-preview") =~ "1:02:03.456"
      assert element_text(html, "#save-preview") =~ "4:36.544"
    end
  end

  describe "two open tabs" do
    test "change the stored marks one at a time and never replace each other's work", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)
      path = "/audiobooks/#{ready.id}/chapters"

      tab_a = visit(conn, path)
      tab_b = visit(conn, path)

      tab_a = mark_at(tab_a, 1_000)
      tab_b = mark_at(tab_b, 9_000)

      assert [%{position_ms: 1_000}, %{position_ms: 9_000}] =
               Library.list_chapter_marks!(ready.id)

      tab_a
      |> assert_has("#chapter-marks li", count: 1)

      tab_b
      |> assert_has("#chapter-marks li", count: 2)

      [first, _second] = Library.list_chapter_marks!(ready.id)

      tab_a
      |> within("#mark-#{first.id}", &click_button(&1, "Unmark"))
      |> assert_has("#chapter-marks li", count: 1)
      |> assert_has("#chapter-marks li", text: "0:09", count: 1)

      assert [%{position_ms: 9_000}] = Library.list_chapter_marks!(ready.id)
    end
  end

  describe "an ineligible book" do
    test "a processing audiobook gets an explanation instead of the player", %{
      conn: conn
    } do
      audiobook = generate(audiobook())

      conn
      |> visit("/audiobooks/#{audiobook.id}/chapters")
      |> assert_has("#chapters-ineligible", text: "needs a finished audiobook")
      |> refute_has("#chapter-audio")
    end

    test "a book with embedded chapters shows them read-only instead of the player", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      input = MediaFixtures.decorated(input_root, "mp3", "libmp3lame", chapters: :multiple)
      %{ready: ready} = ready_audiobook(storage_root, input)

      cleanup_on_exit(ready, storage_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("#chapters-saved", text: "saved in the audio file")
      |> assert_has("#file-chapters")
      |> refute_has("#chapter-audio")
    end

    test "a ready book whose master is missing gets an explanation instead of the player", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_path} =
        chapterless_book(storage_root, input_root)

      File.rm!(master_path)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("#chapters-unavailable", text: "not available")
      |> refute_has("#chapter-audio")
    end

    test "an unknown audiobook is not found", %{conn: conn} do
      {404, _headers, _body} =
        assert_error_sent(404, fn ->
          visit(conn, "/audiobooks/#{Ash.UUIDv7.generate()}/chapters")
        end)
    end
  end

  describe "saving chapters" do
    test "a draft book with marks reviews the write before saving it", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> refute_has("#chapter-save-section")
      |> mark_at(1_000)
      |> mark_at(9_000)
      |> assert_has("#save-preview li", text: "Chapter 1", count: 1)
      |> assert_has("#save-preview li", text: "starts at 0:01", count: 1)
      |> assert_has("#save-preview li", text: "starts at 0:09", count: 1)
      |> assert_has("#chapter-save-section", text: "restoring it makes the saved marks editable")
      |> assert_has("#save-chapters-button")
    end

    test "saving freezes the marks while the write runs", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      # Manual Oban never picks the job up, so the write stays in flight:
      # the page shows the frozen draft and no editing at all.
      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(1_000)
      |> click_button("#save-chapters-button", "Save chapters to file")
      |> assert_has("#chapters-saving", text: "frozen while the write runs")
      |> assert_has("#saving-marks li", text: "Chapter 1", count: 1)
      |> refute_has("#save-chapters-button")
      |> refute_has("#mark-start-button")
    end

    test "the finished write turns the page to the read-only chapters of the file", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> mark_at(9_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      # The worker announced the write on the audiobook's topic. The render
      # flush makes the page process the announcement; it reads the derived
      # state again and shows the file's own chapters.
      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapters-saved", text: "saved in the audio file")
      |> assert_has("#file-chapters li", text: "Chapter 1", count: 1)
      |> assert_has("#file-chapters li", text: "Chapter 2", count: 1)
      |> assert_has("#restore-original-button", text: "Restore original file")
      |> refute_has("#save-chapters-button")
    end

    test "restoring the original returns the saved marks to an editable draft", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> mark_at(9_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring", text: "Restoring the original")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id, "operation" => "restore"}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      # The restored master has no embedded chapters, so the stored marks are
      # the editable draft again — exactly the same list, now changeable.
      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapter-helper")
      |> assert_has("#chapter-marks li", count: 2)
      |> assert_has("#mark-start-button")
      |> mark_at(4_000)
      |> assert_has("#chapter-marks li", count: 3)
    end

    test "another tab saving and restoring clears an earlier mark announcement", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      first =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> assert_has("#chapter-write-status", text: "Marked the chapter start")

      second =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      first |> invalidate_chapters(ready) |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)
      first |> invalidate_chapters(ready) |> assert_has("#chapters-saved")

      second
      |> invalidate_chapters(ready)
      |> click_button("#restore-original-button", "Restore original file")
      |> assert_has("#chapters-restoring")

      first |> invalidate_chapters(ready) |> assert_has("#chapters-restoring")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id, "operation" => "restore"}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      first
      |> invalidate_chapters(ready)
      |> assert_has("#chapter-helper")
      |> assert_has("#chapter-marks li", count: 1)
      |> refute_has("#chapter-write-status", text: "Marked the chapter start")
    end

    test "a cancelled save after replacement reports the actual chaptered file", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      job = chapter_job(ready)

      assert :ok =
               ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      set_chapter_job_state(job, "cancelled")

      session
      |> invalidate_chapters(ready)
      |> assert_has("#chapters-saved")
      |> assert_has("#chapter-operation-failed", text: "file currently has embedded chapters")
      |> refute_has("#chapter-operation-failed", text: "could not be saved")
    end

    test "an already replaced restore keeps the draft frozen while the job retries", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring")

      Process.put(:restore_sync_count, 0)

      sync_fun = fn _path ->
        count = Process.get(:restore_sync_count, 0) + 1
        Process.put(:restore_sync_count, count)
        if count == 3, do: {:error, :sync_failed}, else: :ok
      end

      # The third directory sync is after the atomic restore rename. The file
      # is already chapterless, but the job remains active for its retry.
      assert {:error, :post_replace_sync_failed} =
               ChapterWriteWorker.perform(
                 %Oban.Job{
                   args: %{"audiobook_id" => ready.id, "operation" => "restore"},
                   attempt: 1
                 },
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapters-restoring", text: "Restoring the original")
      |> refute_has("#mark-start-button")
      |> refute_has("#chapter-helper")
    end

    test "the post-settlement announcement refreshes a final restore failure", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_file} =
        chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring")

      job = chapter_job(ready)
      remove_backup_files(master_file)

      assert {:discard, :no_backup} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id, "operation" => "restore"}},
                 root: storage_root
               )

      # The worker's own announcement happens before Oban records the
      # terminal state. The page answers that early invalidation from the
      # still-active job and correctly remains in the restoring state.
      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapters-restoring")

      # Oban settles the row first and emits the stop event for an explicit
      # discard afterwards. Deleting the row is the test-mode representation
      # of that settled ownership answer; the telemetry listener then sends
      # the invalidation that makes the open page read it.
      SoundShelf.Repo.delete!(job)
      :telemetry.execute([:oban, :job, :stop], %{}, %{state: :discard, job: job})

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapters-saved", text: "saved in the audio file")
      |> assert_has("#chapter-restore-gone", text: "No original backup is available")
      |> refute_has("#chapters-restoring")
      |> refute_has("#restore-original-button")
    end

    test "a terminal save with an unavailable master does not claim its state is known", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: path} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      set_chapter_job_state(chapter_job(ready), "cancelled")
      File.rename!(path, path <> ".temporarily-unavailable")

      session
      |> invalidate_chapters(ready)
      |> assert_has("#chapters-unavailable")
      |> assert_has("#chapter-operation-failed", text: "file state could not be checked")
      |> refute_has("#chapter-operation-failed", text: "file state shown here is the actual file")
    end

    test "a terminal pre-replace save failure is shown on the editable draft", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root,
      tmp_dir: tmp_dir
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      executable = SoundShelf.ChapterRemuxControl.write(tmp_dir, "fail")

      assert {:error, _reason} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root,
                 executable: executable
               )

      job = discard_chapter_job(ready)
      :telemetry.execute([:oban, :job, :exception], %{}, %{state: :discard, job: job})

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapter-helper")
      |> assert_has("#chapter-operation-failed", text: "chapters could not be saved")
      |> assert_has("#mark-start-button")
      |> refute_has("#chapters-saving")
    end

    test "a terminal restore failure is shown while the backup remains available", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: path} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring")

      sync_fun = fn _path -> {:error, :sync_failed} end

      assert {:error, :sync_failed} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id, "operation" => "restore"}},
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      job = discard_chapter_job(ready)
      :telemetry.execute([:oban, :job, :exception], %{}, %{state: :discard, job: job})

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapters-saved")
      |> assert_has("#chapter-operation-failed", text: "original file could not be restored")
      |> assert_has("#restore-original-button")
      |> refute_has("#chapters-restoring")

      File.rename!(path, path <> ".temporarily-unavailable")

      session
      |> invalidate_chapters(ready)
      |> assert_has("#chapters-unavailable")
      |> assert_has("#chapter-operation-failed", text: "restore job was discarded")
      |> assert_has("#chapter-operation-failed", text: "file state could not be checked")
    end

    test "an open page across the sweep stops offering the removed backup", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_file} =
        chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#restore-original-button")

      backup_file = sole_backup(master_file)
      aged_backup = age_backup_name(backup_file, 31)
      File.rename!(backup_file, aged_backup)

      assert :ok =
               SoundShelf.Library.ChapterBackupSweepWorker.perform(
                 %Oban.Job{args: %{}},
                 root: storage_root
               )

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapter-restore-gone", text: "No original backup is available")
      |> refute_has("#restore-original-button")
    end

    test "a swept backup leaves the saved chapters read-only without a restore control", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready, absolute_master_path: master_file} =
        chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(1_000)
      |> click_button("#save-chapters-button", "Save chapters to file")
      |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      finish_chapter_jobs(ready)

      backup_file = sole_backup(master_file)
      aged_backup = age_backup_name(backup_file, 31)
      File.rename!(backup_file, aged_backup)
      assert {:ok, 1} = SoundShelf.Storage.sweep_chapter_backups(root: storage_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("#chapters-saved", text: "saved in the audio file")
      |> assert_has("#chapter-restore-gone", text: "No original backup is available")
      |> refute_has("#restore-original-button")
    end

    test "an aac book reviews the first chapter at zero", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      input = MediaFixtures.mono_m4a(input_root, "mono-#{System.unique_integer([:positive])}.m4a")
      %{ready: ready} = ready_audiobook(storage_root, input)
      cleanup_on_exit(ready, storage_root)

      # The first mark sits after zero; the container cannot carry it there,
      # so the review shows the start the file will actually carry.
      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> mark_at(3_000)
      |> mark_at(8_000)
      |> assert_has("#save-preview li", text: "Chapter 1", count: 1)
      |> assert_has("#save-preview li", text: "starts at 0:00", count: 1)
      |> assert_has("#save-preview li", text: "starts at 0:08", count: 1)
    end
  end

  describe "chapter operation state refresh" do
    test "active phases refresh through the current token and stop after confirmed settlement", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")
        |> assert_has("#chapter-operation-status", text: "queued")

      job = latest_chapter_job(ready)
      socket = live_socket(session)
      assert timer = socket.assigns[:write_refresh_timer]

      # A stale token is ignored: the one pending chain is still the same.
      send(session.view.pid, {:refresh_chapter_write, make_ref()})
      session = unwrap(session, &Phoenix.LiveViewTest.render/1)
      assert live_socket(session).assigns[:write_refresh_timer].token == timer.token

      set_chapter_job_state(job, "executing")
      session = invalidate_chapters(session, ready)
      assert_has(session, "#chapter-operation-status", text: "running")

      set_chapter_job_state(job, "retryable")
      session = invalidate_chapters(session, ready)
      assert_has(session, "#chapter-operation-status", text: "waiting to retry")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      set_chapter_job_state(job, "completed")
      send(session.view.pid, {:refresh_chapter_write, timer.token})

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapter-operation-status", text: "chapters were saved")
      |> assert_has("#chapters-saved")

      assert live_socket(session).assigns[:write_refresh_timer] == nil
    end

    test "a retrying restore whose replacement notification was lost reads the chapterless file",
         %{
           conn: conn,
           storage_root: storage_root,
           input_root: input_root
         } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      ready
      |> latest_chapter_job()
      |> set_chapter_job_state("completed")

      session =
        session
        |> invalidate_chapters(ready)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring")
        |> assert_has("#chapter-operation-status", text: "queued")

      restore_job = latest_chapter_job(ready)
      {:ok, %{outcome: :available, reference: reference}} = Library.ready_master(ready.id)

      Process.put(:restore_sync_count, 0)

      sync_fun = fn _path ->
        count = Process.get(:restore_sync_count, 0) + 1
        Process.put(:restore_sync_count, count)
        if count == 3, do: {:error, :sync_failed}, else: :ok
      end

      # The direct media operation is the lost-notification case: the third
      # directory sync fails after the atomic rename, but no worker attempt
      # broadcast reaches the open page.
      assert {:error, :post_replace_sync_failed} =
               Media.restore_original_master(reference,
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      set_chapter_job_state(restore_job, "retryable")
      socket = live_socket(session)
      assert timer = socket.assigns[:write_refresh_timer]
      send(session.view.pid, {:refresh_chapter_write, timer.token})

      session =
        session
        |> unwrap(&Phoenix.LiveViewTest.render/1)
        |> assert_has("#chapter-operation-status", text: "waiting to retry")
        |> assert_has("#chapters-restoring")
        |> assert_has("#restoring-file-chapterless", text: "no embedded chapters")
        |> refute_has("#chapter-helper")
        |> refute_has("#chapter-operation-status", text: "restored")

      set_chapter_job_state(restore_job, "cancelled")
      socket = live_socket(session)
      assert retried_timer = socket.assigns[:write_refresh_timer]
      send(session.view.pid, {:refresh_chapter_write, retried_timer.token})

      session
      |> unwrap(&Phoenix.LiveViewTest.render/1)
      |> assert_has("#chapter-operation-failed", text: "restore job was cancelled")
      |> assert_has("#chapter-operation-failed", text: "currently has no embedded chapters")
      |> assert_has("#chapter-helper")
      |> assert_has("#chapter-marks li", count: 1)
      |> refute_has("#chapter-operation-status", text: "restored")

      assert live_socket(session).assigns[:write_refresh_timer] == nil
    end

    test "a completed restore announces success only with the terminal job and chapterless file",
         %{
           conn: conn,
           storage_root: storage_root,
           input_root: input_root
         } do
      %{ready: ready, absolute_master_path: master_path} =
        chapterless_book(storage_root, input_root)

      original_token = master_identity_token(master_path)

      session =
        conn
        |> visit("/audiobooks/#{ready.id}/chapters")
        |> mark_at(1_000)
        |> click_button("#save-chapters-button", "Save chapters to file")
        |> assert_has("#chapters-saving")

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root
               )

      ready
      |> latest_chapter_job()
      |> set_chapter_job_state("completed")

      session =
        session
        |> invalidate_chapters(ready)
        |> assert_has("#chapters-saved")
        |> click_button("#restore-original-button", "Restore original file")
        |> assert_has("#chapters-restoring")

      restore_job = latest_chapter_job(ready)

      assert :ok =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id, "operation" => "restore"}},
                 root: storage_root
               )

      set_chapter_job_state(restore_job, "completed")
      :telemetry.execute([:oban, :job, :stop], %{}, %{state: :success, job: restore_job})

      session
      |> assert_has("#chapter-operation-status",
        text: "original file was restored",
        timeout: 2_000
      )
      |> assert_has("#chapter-helper")
      |> assert_has("#chapter-marks li", count: 1)

      # Restoration deliberately reuses the original inode, so the completed
      # scan cached before the write is the scan of this file again.
      assert master_identity_token(master_path) == original_token

      session
      |> load_cached_scan(cached_scan(master_path, ready.id, positions_ms: [1_000], total: 1))
      |> assert_has("#chapter-scan-status", text: "Reopened the last completed scan")
      |> assert_has("#chapter-suggestions li", count: 2)
    end
  end

  describe "the audiobook page" do
    test "offers the chapter helper of a ready audiobook", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      %{ready: ready} = chapterless_book(storage_root, input_root)

      conn
      |> visit("/audiobooks/#{ready.id}")
      |> assert_has("a#chapter-helper-link[href='/audiobooks/#{ready.id}/chapters']")
    end
  end

  # The playback position reaches the server through the page's own player
  # hook. PhoenixTest does not run the browser's JavaScript, so the test
  # pushes the same event the hook pushes.
  defp mark_at(session, position_ms) do
    unwrap(session, &render_hook(&1, "mark_start", %{"position_ms" => position_ms}))
  end

  # Browser storage is not available to PhoenixTest either. These events are
  # exactly the validated payload shape the hook reads from its versioned
  # localStorage entry, with the token derived by the same trusted file
  # identity rule as the page.
  defp load_cached_scan(session, payload) do
    unwrap(session, &render_hook(&1, "load_chapter_scan", payload))
  end

  defp cached_scan(master_path, audiobook_id, overrides) do
    base = %{
      "version" => 1,
      "book_id" => audiobook_id,
      "master_token" => master_identity_token(master_path),
      "positions_ms" => [1_000, 6_000],
      "total" => 2,
      "truncated" => false
    }

    Enum.reduce(overrides, base, fn {key, value}, payload ->
      Map.put(payload, Atom.to_string(key), value)
    end)
  end

  defp cached_scan_without_positions(master_path, audiobook_id) do
    payload = cached_scan(master_path, audiobook_id, [])
    Map.delete(payload, "positions_ms")
  end

  defp master_identity_token(path) do
    {:ok, %File.Stat{type: :regular} = stat} = File.lstat(path, time: :posix)

    {executable, args} =
      case :os.type() do
        {:unix, :darwin} -> {"/usr/bin/stat", ["-f", "%.9Fm", "--", path]}
        {:unix, :linux} -> {"stat", ["-c", "%y", "--", path]}
      end

    {mtime, 0} = System.cmd(executable, args)
    identity = {stat.major_device, stat.minor_device, stat.inode, stat.size, String.trim(mtime)}

    identity
    |> :erlang.term_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp element_text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
  end

  defp element_exists?(html, selector) do
    empty =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> Enum.empty?()

    not empty
  end

  defp render_draft_review(_conn, positions_ms, duration_seconds, codec) do
    marks = Enum.map(positions_ms, &%{position_ms: &1})

    render_component(
      &SoundShelfWeb.AudiobookLive.ChapterComponents.draft_review/1,
      marks: marks,
      duration_seconds: duration_seconds,
      codec: codec
    )
  end

  # A ready audiobook whose owned master is a real twelve-second MP3 without
  # embedded chapters, published in the configured test storage root.
  defp chapterless_book(storage_root, input_root) do
    input = MediaFixtures.mono_mp3(input_root, "mono-#{System.unique_integer([:positive])}.mp3")
    fixture = ready_audiobook(storage_root, input)
    cleanup_on_exit(fixture.ready, storage_root)
    fixture
  end

  # A ready audiobook whose owned master is a real twenty-second MP3 with
  # two planted quiet gaps ending near 6.2 and 11.3 seconds.
  defp gapped_book(storage_root, input_root) do
    input =
      MediaFixtures.gapped_mp3(input_root, "gapped-#{System.unique_integer([:positive])}.mp3")

    fixture = ready_audiobook(storage_root, input)
    cleanup_on_exit(fixture.ready, storage_root)
    fixture
  end

  defp cleanup_on_exit(ready, storage_root) do
    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, ready.storage_directory))
    end)
  end

  # Manual worker performs do not complete the Oban row, so the test writes
  # that completion directly before starting the next mutually exclusive
  # chapter operation.
  defp chapter_job(audiobook) do
    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id
      )

    SoundShelf.Repo.one!(query)
  end

  defp latest_chapter_job(audiobook) do
    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id,
        order_by: [desc: job.id],
        limit: 1
      )

    SoundShelf.Repo.one!(query)
  end

  defp set_chapter_job_state(job, state) do
    job
    |> Ecto.Changeset.change(state: state)
    |> SoundShelf.Repo.update!()
  end

  # The socket of the connected page, as the LiveView process holds it. The
  # refresh token is deliberately read here instead of waiting out the ten
  # second timer.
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

  defp invalidate_chapters(session, audiobook) do
    send(session.view.pid, {:chapters_changed, audiobook.id})
    unwrap(session, &Phoenix.LiveViewTest.render/1)
  end

  # Oban records the terminal row before it emits the job event. Manual
  # testing performs the worker outside the engine, so the test writes that
  # terminal state directly before executing the same telemetry event.
  defp discard_chapter_job(audiobook) do
    job = chapter_job(audiobook)
    query = from(oban_job in Oban.Job, where: oban_job.id == ^job.id)
    assert {1, nil} = SoundShelf.Repo.update_all(query, set: [state: "discarded"])
    job
  end

  defp finish_chapter_jobs(audiobook) do
    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id
      )

    SoundShelf.Repo.delete_all(query)
  end

  defp sole_backup(master_file) do
    backup_directory = master_file |> Path.dirname() |> Path.join(".pre-chapters")
    assert [backup] = File.ls!(backup_directory)
    Path.join(backup_directory, backup)
  end

  defp remove_backup_files(master_file) do
    backup_directory = master_file |> Path.dirname() |> Path.join(".pre-chapters")

    backup_directory
    |> File.ls!()
    |> Enum.each(&(backup_directory |> Path.join(&1) |> File.rm!()))
  end

  defp age_backup_name(path, days) do
    timestamp =
      DateTime.utc_now()
      |> DateTime.shift(day: -days)
      |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    aged_name =
      path
      |> Path.basename()
      |> String.replace(~r/\.pre-chapters-\d{8}T\d{6}Z/, ".pre-chapters-#{timestamp}")

    path
    |> Path.dirname()
    |> Path.join(aged_name)
  end

  defp configured_storage_root do
    :sound_shelf
    |> Application.get_env(SoundShelf.Storage)
    |> Keyword.fetch!(:root)
  end
end
