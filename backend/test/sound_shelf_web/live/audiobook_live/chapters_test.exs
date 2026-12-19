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

  import Phoenix.LiveViewTest
  import PhoenixTest
  import SoundShelf.Generator
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Library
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
      |> assert_has("audio#chapter-audio[controls]")
      |> assert_has("button#mark-start-button", text: "Mark start here")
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

    test "a book with embedded chapters gets an explanation instead of the player", %{
      conn: conn,
      storage_root: storage_root,
      input_root: input_root
    } do
      input = MediaFixtures.decorated(input_root, "mp3", "libmp3lame", chapters: :multiple)
      %{ready: ready} = ready_audiobook(storage_root, input)

      cleanup_on_exit(ready, storage_root)

      conn
      |> visit("/audiobooks/#{ready.id}/chapters")
      |> assert_has("#chapters-embedded", text: "already has chapters")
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

  # A ready audiobook whose owned master is a real twelve-second MP3 without
  # embedded chapters, published in the configured test storage root.
  defp chapterless_book(storage_root, input_root) do
    input = MediaFixtures.mono_mp3(input_root, "mono-#{System.unique_integer([:positive])}.mp3")
    fixture = ready_audiobook(storage_root, input)
    cleanup_on_exit(fixture.ready, storage_root)
    fixture
  end

  defp cleanup_on_exit(ready, storage_root) do
    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, ready.storage_directory))
    end)
  end

  defp configured_storage_root do
    :sound_shelf
    |> Application.get_env(SoundShelf.Storage)
    |> Keyword.fetch!(:root)
  end
end
