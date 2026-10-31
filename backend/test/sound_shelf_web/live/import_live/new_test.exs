defmodule SoundShelfWeb.ImportLive.NewTest do
  @moduledoc """
  The explicit approval of one local upload.

  Choosing a file never accepts anything. Only an explicit submission
  stages the file and starts the import, and the staged file is accepted
  through the domain's own action.
  """

  use SoundShelfWeb.ConnCase, async: false

  import PhoenixTest

  alias SoundShelf.Library
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage

  @moduletag :tmp_dir
  @byte_limit 1_073_741_824

  setup %{conn: conn, tmp_dir: tmp_dir} do
    storage_root = Path.join(tmp_dir, "storage")
    previous = Application.get_env(:sound_shelf, SoundShelf.Storage)

    # The view stages into the configured storage root, like production
    # does. The test points that configuration at its own private directory
    # and restores the previous configuration when the test ends.
    Application.put_env(:sound_shelf, SoundShelf.Storage,
      root: storage_root,
      max_upload_bytes: @byte_limit
    )

    on_exit(fn -> restore_storage_config(previous) end)

    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint), storage_root: storage_root}
  end

  describe "the upload form" do
    test "names every field and the accepted file types", %{conn: conn} do
      conn
      |> visit("/imports/new")
      |> assert_has("h1", text: "New import")
      |> assert_has("label[for='import_title']", text: "Title")
      |> assert_has("label[for='import_author']", text: "Author")
      |> assert_has("label[for='import_series']", text: "Series (optional)")
      |> assert_has("label[for='import_source_url']", text: "Source details URL (optional)")
      |> assert_has("label", text: "Audio file")
      |> assert_has("p", text: "Choose one MP3 or M4A file, up to 1 GB.")
      |> assert_has("button[type='submit']", text: "Accept upload")
    end

    test "choosing a file does not accept anything", %{conn: conn, tmp_dir: tmp_dir} do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      conn
      |> visit("/imports/new")
      |> upload("Audio file", source)
      |> assert_has("p", text: "book.mp3")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end
  end

  describe "an accepted upload" do
    test "accepts an uploaded MP3 and starts its import", %{conn: conn, tmp_dir: tmp_dir} do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Series (optional)", with: "The Long Series")
        |> fill_in("Source details URL (optional)", with: "https://example.invalid/book")
        |> upload("Audio file", source)
        |> submit()

      # the page only leaves the form once the acceptance was committed
      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.series == "The Long Series"
      assert audiobook.source_url == "https://example.invalid/book"
      assert audiobook.state == :processing
      assert audiobook.acquisition_kind == :upload

      # the import starts with the record, and it carries nothing but the
      # identity of the audiobook
      assert [job] = Repo.all(Oban.Job)
      assert job.worker == "SoundShelf.Library.ImportWorker"
      assert job.args == %{"audiobook_id" => audiobook.id}
    end

    test "accepts an uploaded M4A and starts its import", %{conn: conn, tmp_dir: tmp_dir} do
      source = MediaFixtures.mono_m4a(tmp_dir, "book.m4a")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Other Book")
        |> fill_in("Author", with: "B. Writer")
        |> upload("Audio file", source)
        |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Other Book"
      assert [job] = Repo.all(Oban.Job)
      assert job.args == %{"audiobook_id" => audiobook.id}
    end
  end

  describe "a refused upload" do
    test "refuses a submission without a file", %{conn: conn, storage_root: storage_root} do
      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "The Long Book")
      |> fill_in("Author", with: "A. Writer")
      |> submit()
      |> assert_has("#import-messages", text: "Choose one audio file to upload.")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "refuses a file type that is not accepted", %{conn: conn, tmp_dir: tmp_dir} do
      source = Path.join(tmp_dir, "book.wav")
      File.write!(source, "not audio")

      session = visit(conn, "/imports/new")

      # The accepted file types come from the backend's own allowlist, so
      # the client refuses the file before it is transferred.
      assert_raise ArgumentError, ~r/only file types specified/, fn ->
        upload(session, "Audio file", source)
      end
    end

    test "refuses a file that is larger than the upload limit", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      Application.put_env(:sound_shelf, SoundShelf.Storage,
        root: Application.get_env(:sound_shelf, SoundShelf.Storage)[:root],
        max_upload_bytes: 1024
      )

      session = visit(conn, "/imports/new")

      assert_raise ArgumentError, ~r/exceeded the maximum file size/, fn ->
        upload(session, "Audio file", source)
      end
    end

    test "refuses a file whose content does not match its name", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = Path.join(tmp_dir, "book.mp3")
      File.write!(source, "this is not an mp3 recording")

      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "The Long Book")
      |> fill_in("Author", with: "A. Writer")
      |> upload("Audio file", source)
      |> submit()
      |> assert_has("#import-messages",
        text: "That file could not be stored as an MP3 or M4A recording."
      )

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "refuses metadata without a title or an author", %{
      conn: conn,
      storage_root: storage_root
    } do
      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "  ")
      |> submit()
      |> assert_has("#import-messages", text: "A title is required.")
      |> assert_has("#import-messages", text: "An author is required.")
      |> assert_has("input[name='import[title]']", value: "")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "refuses privileged input that is not part of the form", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> upload("Audio file", source)

      # A field that the form does not offer is refused before anything is
      # staged.
      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{"title" => "The Long Book", "author" => "A. Writer", "state" => "ready"}
        })

      assert element_text(html, "#import-messages") =~
               "The form contained a field that is not part of an upload."

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end
  end

  describe "a rejected upload" do
    test "keeps the metadata, asks for the file again and leaves nothing behind", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")
      long_title = String.duplicate("a", 600)

      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: long_title)
      |> fill_in("Author", with: "A. Writer")
      |> upload("Audio file", source)
      |> submit()
      |> assert_has("#import-messages", text: "The upload was not accepted.")
      |> assert_has("#import-messages", text: "The title was not accepted.")
      |> assert_has("#import-messages", text: "Select the file again and submit the upload.")
      |> assert_has("input[name='import[title]']", value: long_title)

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # the rejected upload left no file behind
      author_directory = Path.join(storage_root, "A. Writer")
      assert stored_files(storage_root) == []
      assert File.ls!(author_directory) == []
    end
  end

  describe "an uncertain upload" do
    test "keeps the file and links to the library without replaying it", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      # The record cannot be written, so the outcome of the acceptance
      # cannot be read.
      Repo.query!("ALTER TABLE audiobooks RENAME TO audiobooks_unreadable")

      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "The Long Book")
      |> fill_in("Author", with: "A. Writer")
      |> upload("Audio file", source)
      |> submit()
      |> assert_has("#import-status", text: "The outcome of the upload is unknown.")
      |> assert_has("#import-status a[href='/audiobooks']", text: "Open the library")

      # the staged file is kept, so the upload is never replayed blindly
      assert stored_files(storage_root) != []

      Repo.query!("ALTER TABLE audiobooks_unreadable RENAME TO audiobooks")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end
  end

  describe "the pending acceptance" do
    test "shows that the upload is being accepted before it is staged", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      # The domain refuses this title, so the acceptance ends on the form
      # instead of leaving it.
      title = String.duplicate("a", 600)

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: title)
        |> fill_in("Author", with: "A. Writer")
        |> upload("Audio file", source)

      # The render the server sends when it answers the submission is the
      # pending state: the upload is not staged yet and the form is closed.
      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{"title" => title, "author" => "A. Writer"}
        })

      assert element_text(html, "#import-status") =~ "The upload is being accepted."
      assert element_attribute(html, "button[type=submit]", "disabled") != nil

      # The acceptance continues after the pending state, and the render
      # waits for it.
      rendered = Phoenix.LiveViewTest.render(session.view)
      assert element_text(rendered, "#import-messages") =~ "The upload was not accepted."
    end
  end

  describe "escaped and accessible messages" do
    test "escapes the submitted metadata and keeps it editable", %{conn: conn} do
      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "<script>alert(1)</script>")
      |> submit()
      |> assert_has("#import-messages", text: "An author is required.")
      |> assert_has("input[name='import[title]']", value: "<script>alert(1)</script>")
      |> refute_has("script")
    end
  end

  describe "the request protections" do
    # The upload is a live event, so it travels over the live socket, whose
    # origin is checked. The CSRF protection of the browser pipeline stays
    # in place as well: no route accepts a request that would need a token.
    test "refuses a socket connection from a foreign origin" do
      conn =
        build_conn()
        |> put_req_header("origin", "https://foreign.example")
        |> Phoenix.Socket.Transport.check_origin(
          Phoenix.LiveView.Socket,
          SoundShelfWeb.Endpoint,
          []
        )

      assert conn.halted
      assert conn.status == 403
    end

    test "allows a socket connection from the configured host" do
      conn =
        build_conn()
        |> put_req_header("origin", "http://localhost")
        |> Phoenix.Socket.Transport.check_origin(
          Phoenix.LiveView.Socket,
          SoundShelfWeb.Endpoint,
          []
        )

      refute conn.halted
    end
  end

  defp restore_storage_config(nil), do: Application.delete_env(:sound_shelf, Storage)

  defp restore_storage_config(config),
    do: Application.put_env(:sound_shelf, Storage, config)

  # The text of the first element that the selector finds.
  defp element_text(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
  end

  # The attribute of the first element that the selector finds.
  defp element_attribute(html, selector, name) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute(name)
  end

  # The stored files of the private storage root, if there are any.
  defp stored_files(root) do
    root
    |> Path.join("**")
    |> Path.wildcard(match_dot: true)
    |> Enum.filter(&File.regular?(&1))
  end
end
