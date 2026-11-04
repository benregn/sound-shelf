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
  alias SoundShelfWeb.ImportLive.New

  @moduletag :tmp_dir
  @byte_limit 1_073_741_824

  setup %{conn: conn, tmp_dir: tmp_dir} do
    storage_root = Path.join(tmp_dir, "storage")

    # The view stages into the storage root of the session, like production
    # does. The session is signed server data, so the test names its own
    # private root without changing the configuration of the application.
    conn =
      conn
      |> upload_session(storage_root)
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)

    {:ok, conn: conn, storage_root: storage_root}
  end

  describe "the upload form" do
    test "defaults to upload and preserves entered values while switching modes", %{
      conn: conn,
      storage_root: storage_root
    } do
      session =
        conn
        |> visit("/imports/new")
        |> assert_has("select[name='import[mode]']", selected: "Local upload")
        |> assert_has("input[type='file'][accept='.mp3,.m4a']")

      session =
        session
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Series (optional)", with: "Series")
        |> fill_in("Source details URL (optional)", with: "https://example.invalid/source")
        |> fill_in("Cover image URL (optional)", with: "https://example.invalid/cover.jpg")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "https://example.invalid/list.m3u8")

      session
      |> assert_has("input[name='import[playlist_url]']",
        value: "https://example.invalid/list.m3u8"
      )
      |> assert_has("input[name='import[title]']", value: "The Long Book")
      |> assert_has("input[name='import[series]']", value: "Series")
      |> assert_has("input[name='import[source_url]']", value: "https://example.invalid/source")
      |> assert_has("input[name='import[cover_image_url]']",
        value: "https://example.invalid/cover.jpg"
      )

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # The inactive playlist field is disabled, so neither a browser nor
      # the PhoenixTest form helpers send it; the mode switch is driven
      # with only the selector value, like the browser does.
      session =
        unwrap(session, fn view ->
          view
          |> Phoenix.LiveViewTest.element("#import-form")
          |> Phoenix.LiveViewTest.render_change(%{"import" => %{"mode" => "upload"}})
        end)

      session
      |> assert_has("input[name='import[playlist_url]']",
        value: "https://example.invalid/list.m3u8"
      )
      |> assert_has("input[name='import[series]']", value: "Series")
      |> assert_has("input[name='import[source_url]']", value: "https://example.invalid/source")
      |> assert_has("input[name='import[cover_image_url]']",
        value: "https://example.invalid/cover.jpg"
      )

      session =
        unwrap(session, fn view ->
          view
          |> Phoenix.LiveViewTest.element("#import-form")
          |> Phoenix.LiveViewTest.render_change(%{"import" => %{"mode" => "hls"}})
        end)

      session
      |> assert_has("input[name='import[playlist_url]']",
        value: "https://example.invalid/list.m3u8"
      )
      |> assert_has("input[name='import[title]']", value: "The Long Book")
      |> assert_has("input[name='import[author]']", value: "A. Writer")
      |> assert_has("label", text: "Audio file")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "a refused submission renders the mode it was submitted in", %{conn: conn} do
      # The submission names a mode the last change event never set, so the
      # socket still holds the upload mode of the mount.
      session =
        conn
        |> visit("/imports/new")
        |> unwrap(
          &Phoenix.LiveViewTest.render_submit(&1, :submit, %{
            "import" => %{"mode" => "hls"}
          })
        )

      assert_has(session, "select[name='import[mode]']", selected: "HLS playlist")
      refute_has(session, "input#import_playlist_url[disabled]")
      assert_has(session, "input[type='file'][disabled]")
      assert_has(session, "button[type='submit']", text: "Accept import")
      assert_has(session, "#import-messages", text: "The import was not accepted.")
    end

    test "upload approval ignores an inactive invalid playlist", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session = conn |> visit("/imports/new") |> upload("Audio file", source)

      # The playlist field is disabled in upload mode, so a browser never
      # sends it; this crafts the request to prove the server ignores an
      # inactive invalid playlist.
      session =
        unwrap(
          session,
          &Phoenix.LiveViewTest.render_submit(&1, :submit, %{
            "import" => %{
              "mode" => "upload",
              "title" => "Upload book",
              "author" => "A. Writer",
              "playlist_url" => "not a URL"
            }
          })
        )

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)
      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "Upload book"
      assert audiobook.playlist_url == nil

      # the file was staged, so the inactive playlist blocked nothing
      assert audiobook.upload_path != nil

      assert storage_root
             |> Path.join(audiobook.upload_path)
             |> File.exists?()

      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "refused upload retains playlist and disabled playlist does not block upload", %{
      conn: conn
    } do
      session =
        conn
        |> visit("/imports/new")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "not a URL")

      session =
        unwrap(session, fn view ->
          view
          |> Phoenix.LiveViewTest.element("#import-form")
          |> Phoenix.LiveViewTest.render_change(%{"import" => %{"mode" => "upload"}})
        end)

      assert_has(session, "input#import_playlist_url[disabled]")

      session =
        unwrap(
          session,
          &Phoenix.LiveViewTest.render_submit(&1, :submit, %{
            "import" => %{
              "mode" => "upload",
              "title" => "Upload book",
              "playlist_url" => "not a URL"
            }
          })
        )

      assert_has(session, "input[name='import[playlist_url]']", value: "not a URL")

      session =
        unwrap(session, fn view ->
          view
          |> Phoenix.LiveViewTest.element("#import-form")
          |> Phoenix.LiveViewTest.render_change(%{"import" => %{"mode" => "hls"}})
        end)

      assert_has(session, "input[name='import[playlist_url]']", value: "not a URL")
    end

    test "HLS approval ignores an invalid playlist and does not consume a selected upload", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session = conn |> visit("/imports/new") |> upload("Audio file", source)

      # The selected file belongs to the inactive upload mode; this crafts
      # the HLS request to prove the file is not required, consumed, or
      # staged by it.
      session =
        unwrap(
          session,
          &Phoenix.LiveViewTest.render_submit(&1, :submit, %{
            "import" => %{
              "mode" => "hls",
              "title" => "HLS book",
              "author" => "A. Writer",
              "playlist_url" => "not a URL"
            }
          })
        )

      # The playlist is refused before anything is reserved, so the
      # import is refused with it.
      assert_has(session, "#import-messages", text: "must be an HTTPS URL without credentials")
      assert_has(session, "input[name='import[playlist_url]']", value: "not a URL")

      # The file of the inactive mode was not consumed.
      assert_has(session, "p", text: "book.mp3")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # The same file is still there to approve in its own mode, so the
      # HLS refusal neither consumed nor staged it.
      session =
        session
        |> select("Source", option: "Local upload")
        |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.acquisition_kind == :upload
      assert audiobook.upload_path != nil

      assert storage_root
             |> Path.join(audiobook.upload_path)
             |> File.exists?()

      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "names every field and the accepted file types", %{conn: conn} do
      conn
      |> visit("/imports/new")
      |> assert_has("h1", text: "New import")
      |> assert_has("label[for='import_title']", text: "Title")
      |> assert_has("label[for='import_author']", text: "Author")
      |> assert_has("label[for='import_series']", text: "Series (optional)")
      |> assert_has("label[for='import_source_url']", text: "Source details URL (optional)")
      |> assert_has("label[for='import_cover_image_url']", text: "Cover image URL (optional)")
      |> assert_has("input[name='import[cover_image_url]'][aria-describedby='cover-url-guidance']")
      |> assert_has("input[name='import[cover_image_url]'][aria-invalid='false']")
      |> refute_has("#cover-url-error")
      |> assert_has("p",
        text: "Use an HTTPS image URL, up to 2048 characters. The image is fetched only after you accept the import."
      )
      |> assert_has("label", text: "Audio file")
      |> assert_has("input[type='file'][aria-describedby='audio-file-guidance']")
      |> assert_has("#audio-file-guidance", text: "Choose one MP3 or M4A file, up to 1 GB.")
      |> assert_has("button[type='submit']", text: "Accept upload")
    end

    test "names the error of every field for the field itself", %{conn: conn} do
      session =
        conn
        |> visit("/imports/new")
        |> select("Source", option: "HLS playlist")
        |> submit()

      # every field of the form points at its own error
      assert_has(session, "input[name='import[title]'][aria-invalid='true']")

      assert_has(
        session,
        "input[name='import[title]'][aria-describedby='import_title-error-0']"
      )

      assert_has(session, "input[name='import[author]'][aria-invalid='true']")

      assert_has(
        session,
        "input[name='import[author]'][aria-describedby='import_author-error-0']"
      )

      assert_has(session, "input[name='import[playlist_url]'][aria-invalid='true']")

      assert_has(
        session,
        "input[name='import[playlist_url]'][aria-describedby='import_playlist_url-error-0']"
      )

      # the errors themselves are the elements the fields point at
      assert_has(session, "#import_title-error-0", text: "is required")
      assert_has(session, "#import_author-error-0", text: "is required")
      assert_has(session, "#import_playlist_url-error-0", text: "is required")
    end

    test "choosing a file does not accept anything", %{conn: conn, tmp_dir: tmp_dir} do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      conn
      |> visit("/imports/new")
      |> upload("Audio file", source)
      |> fill_in("Cover image URL (optional)", with: "https://covers.example.invalid/book.jpg")
      |> assert_has("p", text: "book.mp3")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end
  end

  describe "the session upload options" do
    test "are an assign of the mounted view and never reach the page", %{
      conn: conn,
      storage_root: storage_root
    } do
      session = visit(conn, "/imports/new")

      # The options of the signed session are regular server state: an
      # assign the view reads, not a private entry of the socket.
      socket = live_socket(session)

      assert socket.assigns.upload_storage == %{
               root: Path.expand(storage_root),
               max_upload_bytes: @byte_limit
             }

      refute Map.has_key?(socket.private, :upload_storage)

      # The storage root is never rendered and never becomes a form input.
      html = Phoenix.LiveViewTest.render(session.view)
      refute html =~ storage_root
      refute_has(session, "input[name='import[root]']")
      refute_has(session, "input", value: storage_root)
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
        |> fill_in("Cover image URL (optional)", with: "https://covers.example.invalid/book.jpg")
        |> upload("Audio file", source)
        |> submit()

      # the page only leaves the form once the acceptance was committed
      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.series == "The Long Series"
      assert audiobook.source_url == "https://example.invalid/book"
      assert audiobook.cover_image_url == "https://covers.example.invalid/book.jpg"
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
      assert audiobook.cover_image_url == nil
      assert [job] = Repo.all(Oban.Job)
      assert job.args == %{"audiobook_id" => audiobook.id}
    end
  end

  describe "an approved HLS import" do
    test "accepts the approved metadata and navigates to the audiobook", %{
      conn: conn,
      storage_root: storage_root
    } do
      playlist = "https://media.example.com/book/playlist.m3u8"

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Series (optional)", with: "The Long Series")
        |> fill_in("Source details URL (optional)",
          with: "https://example.com/books/the-long-book"
        )
        |> fill_in("Cover image URL (optional)", with: "https://covers.example.com/book.jpg")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: playlist)
        |> submit()

      # the page only leaves the form once the acceptance was committed
      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.series == "The Long Series"

      # the playlist and the source details are two different URLs
      assert audiobook.playlist_url == playlist
      assert audiobook.source_url == "https://example.com/books/the-long-book"
      assert audiobook.cover_image_url == "https://covers.example.com/book.jpg"
      assert audiobook.acquisition_kind == :hls
      assert audiobook.state == :processing

      # the recording is acquired later, so the record starts without one
      assert audiobook.upload_path == nil

      # the import starts with the record, and it carries nothing but the
      # identity of the audiobook
      assert [job] = Repo.all(Oban.Job)
      assert job.worker == "SoundShelf.Library.ImportWorker"
      assert job.args == %{"audiobook_id" => audiobook.id}

      # the record owns the reserved directory of the import
      assert storage_root
             |> Path.join(audiobook.storage_directory)
             |> File.exists?()

      assert stored_media_files(storage_root) == []
    end

    test "refuses blank fields, keeps them editable and accepts the corrected input", %{
      conn: conn,
      storage_root: storage_root
    } do
      session =
        conn
        |> visit("/imports/new")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Title", with: "  ")
        |> submit()

      assert_has(session, "#import-messages li", text: "is required", count: 3)

      # every field shows its own error and stays editable
      assert_has(session, "input[name='import[title]'].input-error")
      assert_has(session, "input[name='import[author]'].input-error")
      assert_has(session, "input[name='import[playlist_url]'].input-error")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # the corrected input is accepted
      session =
        session
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")
        |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert audiobook.playlist_url == "https://media.example.com/book/playlist.m3u8"
      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "refuses a playlist the domain refuses and keeps the values editable", %{
      conn: conn,
      storage_root: storage_root
    } do
      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "http://media.example.com/book.m3u8")
        |> submit()

      assert_has(session, "#import-messages", text: "must be an HTTPS URL without credentials")
      assert_has(session, "input[name='import[playlist_url]'].input-error")

      # the approved details stay editable
      assert_has(session, "input[name='import[playlist_url]']", value: "http://media.example.com/book.m3u8")

      assert_has(session, "input[name='import[title]']", value: "The Long Book")
      assert_has(session, "input[name='import[author]']", value: "A. Writer")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # the refused acceptance left no reservation behind
      assert stored_files(storage_root) == []

      # a playlist with credentials and a non-default port is refused the
      # same way, before anything is reserved
      session =
        session
        |> fill_in("Playlist URL", with: "https://user:password@media.example.com:8443/book.m3u8")
        |> submit()

      assert_has(session, "#import-messages", text: "must be an HTTPS URL without credentials")

      assert_has(
        session,
        "input[name='import[playlist_url]']",
        value: "https://user:password@media.example.com:8443/book.m3u8"
      )

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # the corrected playlist is accepted
      session
      |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")
      |> submit()
      |> assert_path(~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.playlist_url == "https://media.example.com/book/playlist.m3u8"
      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "refuses a title the domain refuses and keeps it editable", %{
      conn: conn,
      storage_root: storage_root
    } do
      long_title = String.duplicate("a", 600)

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: long_title)
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")
        |> submit()

      assert_has(session, "#import-messages", text: "length must be less than or equal to 512")
      assert_has(session, "input[name='import[title]']", value: long_title)

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "ignores the file of the inactive upload mode", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session = conn |> visit("/imports/new") |> upload("Audio file", source)

      session =
        session
        |> select("Source", option: "HLS playlist")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")
        |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.acquisition_kind == :hls
      assert Repo.aggregate(Oban.Job, :count) == 1

      # the file of the inactive mode was never staged and never consumed
      assert stored_media_files(storage_root) == []
      assert File.exists?(source)
    end

    test "reports an unavailable storage without a record or a job", %{
      conn: conn,
      tmp_dir: tmp_dir
    } do
      # the storage root cannot be created, because its parent is a file
      blocked = Path.join(tmp_dir, "blocked")
      File.write!(blocked, "not a directory")
      storage_root = Path.join(blocked, "storage")

      session =
        conn
        |> upload_session(storage_root)
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")
        |> submit()

      assert_has(session, "#import-messages", text: "Storage is not available on this server.")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end
  end

  describe "the pending HLS acceptance" do
    test "shows the pending acceptance and refuses a repeated activation", %{
      conn: conn,
      storage_root: storage_root
    } do
      playlist = "https://media.example.com/book/playlist.m3u8"

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: playlist)

      socket = live_socket(session)

      # The submission is handled in the test process, so the self message
      # of the acceptance stays under the control of the test and the
      # pending state can be observed.
      {:noreply, pending} =
        New.handle_event(
          "submit",
          %{
            "import" => %{
              "mode" => "hls",
              "title" => "The Long Book",
              "author" => "A. Writer",
              "playlist_url" => playlist
            }
          },
          socket
        )

      # The page says that the import is being accepted and refuses a
      # second submission.
      page = page_of(conn, pending)
      assert_has(page, "#import-status[role='status']", text: "The import is being accepted.")
      assert_has(page, "button[type='submit'][disabled]")

      # Nothing was accepted yet.
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # A repeated submission cannot start a second acceptance.
      {:noreply, repeated} =
        New.handle_event(
          "submit",
          %{
            "import" => %{
              "mode" => "hls",
              "title" => "The Long Book",
              "author" => "A. Writer",
              "playlist_url" => playlist
            }
          },
          pending
        )

      assert repeated.assigns.status == :pending
      assert repeated.assigns.messages == []
      assert repeated.assigns.metadata == pending.assigns.metadata

      # The repeated activation started no acceptance and no job.
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # A changed mode and changed metadata cannot change the acceptance
      # that is already running.
      {:noreply, changed} =
        New.handle_event(
          "validate",
          %{
            "import" => %{
              "mode" => "upload",
              "title" => "Another Book",
              "author" => "Another Writer"
            }
          },
          pending
        )

      assert changed.assigns.mode == "hls"
      assert changed.assigns.metadata == pending.assigns.metadata
      assert changed.assigns.status == :pending

      # Only one acceptance was asked for.
      assert_received :accept_hls
      refute_received :accept_hls

      # The acceptance commits the record and its job, and the page leaves
      # the form for that record.
      {:noreply, accepted} = New.handle_info(:accept_hls, pending)

      assert {:live, :redirect, %{to: to}} = accepted.redirected
      assert [audiobook] = Library.list_audiobooks!().results
      assert to == "/audiobooks/#{audiobook.id}"
      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.playlist_url == playlist
      assert audiobook.acquisition_kind == :hls

      assert [job] = Repo.all(Oban.Job)
      assert job.worker == "SoundShelf.Library.ImportWorker"
      assert job.args == %{"audiobook_id" => audiobook.id}
    end
  end

  describe "an uncertain HLS acceptance" do
    test "shows the unknown outcome and keeps the reservation", %{
      conn: conn,
      storage_root: storage_root
    } do
      playlist = "https://media.example.com/book/playlist.m3u8"

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: playlist)

      socket = live_socket(session)

      {:noreply, pending} =
        New.handle_event(
          "submit",
          %{
            "import" => %{
              "mode" => "hls",
              "title" => "The Long Book",
              "author" => "A. Writer",
              "playlist_url" => playlist
            }
          },
          socket
        )

      # The acceptance was asked for once.
      assert_received :accept_hls

      # The record cannot be written, so the outcome of the acceptance
      # cannot be read.
      Repo.query!("ALTER TABLE audiobooks RENAME TO audiobooks_unreadable")

      {:noreply, uncertain} = New.handle_info(:accept_hls, pending)

      # The table is restored before anything is asserted, so a failed
      # assertion cannot leave the suite without its table.
      Repo.query!("ALTER TABLE audiobooks_unreadable RENAME TO audiobooks")

      page = page_of(conn, uncertain)

      # The page says that the outcome is unknown and where to look.
      assert_has(page, "#import-status[role='alert']", text: "The outcome of the import is unknown.")

      assert_has(page, "#import-status a[href='/audiobooks']", text: "Open the library")

      assert_has(page, "#import-status", text: "The reserved identity was kept and nothing is retried on its own.")

      # An unknown outcome is not a known refusal.
      assert uncertain.assigns.messages == []
      refute uncertain.assigns.reselect
      refute_has(page, "#import-messages")

      # The approved details stay editable.
      assert_has(page, "input[name='import[title]']", value: "The Long Book")
      assert_has(page, "input[name='import[author]']", value: "A. Writer")
      assert_has(page, "input[name='import[playlist_url]']", value: playlist)

      # Nothing was committed.
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # The uncertain outcome was not replayed on its own.
      refute_received :accept_hls

      # The reservation of the uncertain acceptance is kept, and it holds
      # no media.
      assert stored_files(storage_root) == [
               Path.join([storage_root, "A. Writer", "The Long Book", ".sound-shelf-owner"])
             ]

      assert stored_media_files(storage_root) == []

      # Reopening the page creates nothing and replays nothing.
      conn
      |> visit("/imports/new")
      |> assert_has("h1", text: "New import")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      assert stored_files(storage_root) == [
               Path.join([storage_root, "A. Writer", "The Long Book", ".sound-shelf-owner"])
             ]

      assert stored_media_files(storage_root) == []
    end
  end

  describe "cover URL validation" do
    test "rejects an invalid cover URL before staging and keeps the upload editable", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> fill_in("Cover image URL (optional)", with: "http://covers.example.invalid/book.jpg")
        |> upload("Audio file", source)
        |> submit()

      assert element_attribute(
               Phoenix.LiveViewTest.render(session.view),
               "input[name='import[cover_image_url]']",
               "class"
             ) == ["w-full input input-error"]

      assert_has(
        session,
        "input[name='import[cover_image_url]'][aria-describedby='cover-url-guidance cover-url-error']"
      )

      assert_has(session, "#cover-url-error", text: "must be an HTTPS URL without credentials")

      refute_has(session, "#import-messages", text: "Select the file again")
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # a cover URL on a non-default port is refused before staging as well
      session =
        session
        |> fill_in("Cover image URL (optional)",
          with: "https://covers.example.invalid:8443/book.jpg"
        )
        |> submit()

      assert_has(session, "#cover-url-error", text: "must be an HTTPS URL without credentials")

      assert_has(
        session,
        "input[name='import[cover_image_url]']",
        value: "https://covers.example.invalid:8443/book.jpg"
      )

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      session
      |> fill_in("Cover image URL (optional)", with: "https://covers.example.invalid/book.jpg")
      |> submit()
      |> assert_path(~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.cover_image_url == "https://covers.example.invalid/book.jpg"
      assert Repo.aggregate(Oban.Job, :count) == 1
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

    test "refuses a submission without a file and keeps the retained playlist", %{conn: conn} do
      session =
        conn
        |> visit("/imports/new")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: "https://media.example.com/book/playlist.m3u8")

      # The playlist field is disabled in upload mode, so a browser never
      # sends it; the mode switch and the submission are driven with the
      # values a browser sends.
      session =
        unwrap(session, fn view ->
          view
          |> Phoenix.LiveViewTest.element("#import-form")
          |> Phoenix.LiveViewTest.render_change(%{"import" => %{"mode" => "upload"}})
        end)

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{
            "mode" => "upload",
            "title" => "The Long Book",
            "author" => "A. Writer"
          }
        })

      assert element_text(html, "#import-messages") =~ "Choose one audio file to upload."

      assert element_attribute(html, "input[name='import[playlist_url]']", "value") == [
               "https://media.example.com/book/playlist.m3u8"
             ]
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
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      conn = upload_session(conn, storage_root, 1024)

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
      source = Path.join(tmp_dir, "broken.mp3")
      File.write!(source, "this is not an mp3 recording")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> upload("Audio file", source)
        |> submit()

      assert_has(session, "#import-messages", text: "That file could not be stored as an MP3 or M4A recording.")

      # The file was consumed before it was staged, so the user is asked
      # for the file again.
      assert_has(session, "#import-messages", text: "Select the file again and submit the upload.")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []

      # The corrected recording can be chosen again and is accepted.
      corrected = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session
      |> upload("Audio file", corrected)
      |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert Repo.aggregate(Oban.Job, :count) == 1
    end

    test "refuses metadata without a title or an author", %{
      conn: conn,
      storage_root: storage_root
    } do
      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "  ")
        |> submit()

      assert_has(session, "#import-messages li", text: "is required", count: 2)

      assert element_attribute(
               Phoenix.LiveViewTest.render(session.view),
               "input[name='import[title]']",
               "value"
             ) == []

      # Every field shows its own error, not only the summary of the page.
      assert_has(session, "p.text-error", text: "is required", count: 2)
      assert_has(session, "input[name='import[title]'].input-error")
      assert_has(session, "input[name='import[author]'].input-error")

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

  describe "malformed metadata" do
    test "refuses a malformed import envelope", %{conn: conn} do
      session = visit(conn, "/imports/new")

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => "not a form"
        })

      assert element_text(html, "#import-messages") =~ "The upload form could not be read."
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "refuses a list import envelope", %{conn: conn} do
      session = visit(conn, "/imports/new")

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => ["not", "a", "form"]
        })

      assert element_text(html, "#import-messages") =~ "The upload form could not be read."
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "refuses a nested cover URL and keeps the field editable", %{conn: conn} do
      session = visit(conn, "/imports/new")

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{
            "title" => "The Long Book",
            "author" => "A. Writer",
            "cover_image_url" => %{"nested" => "not text"}
          }
        })

      assert element_text(html, "#import-messages") =~ "The metadata of an upload must be text."
      assert element_attribute(html, "input[name='import[cover_image_url]']", "value") == []
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "refuses a list cover URL and keeps the field editable", %{conn: conn} do
      session = visit(conn, "/imports/new")

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{
            "title" => "The Long Book",
            "author" => "A. Writer",
            "cover_image_url" => ["https://covers.example.invalid/book.jpg"]
          }
        })

      assert element_text(html, "#import-messages") =~ "The metadata of an upload must be text."
      assert element_attribute(html, "input[name='import[cover_image_url]']", "value") == []
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "refuses a cover URL longer than 2048 characters", %{conn: conn} do
      too_long = "https://covers.example.invalid/" <> String.duplicate("a", 2020)

      session = visit(conn, "/imports/new")

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{
            "title" => "The Long Book",
            "author" => "A. Writer",
            "cover_image_url" => too_long
          }
        })

      assert element_text(html, "#import-messages") =~
               "length must be less than or equal to 2048"

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "refuses a nested title and keeps the form editable", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> upload("Audio file", source)

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{"title" => %{"nested" => "not text"}, "author" => "A. Writer"}
        })

      assert element_text(html, "#import-messages") =~ "The metadata of an upload must be text."

      # The malformed value is not shown, and the known fields are still
      # editable.
      assert element_attribute(html, "input[name='import[title]']", "value") == []
      assert element_attribute(html, "input[name='import[author]']", "value") == ["A. Writer"]

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "refuses a list of titles and keeps the form editable", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> upload("Audio file", source)

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{"title" => ["not", "text"], "author" => "A. Writer"}
        })

      assert element_text(html, "#import-messages") =~ "The metadata of an upload must be text."
      assert element_attribute(html, "input[name='import[title]']", "value") == []

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "refuses a nested optional field and keeps the form editable", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> upload("Audio file", source)

      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{
            "title" => "The Long Book",
            "author" => "A. Writer",
            "series" => %{"nested" => "not text"}
          }
        })

      assert element_text(html, "#import-messages") =~ "The metadata of an upload must be text."

      # The known text fields are still editable, and the malformed one is
      # empty.
      assert element_attribute(html, "input[name='import[title]']", "value") == ["The Long Book"]
      assert element_attribute(html, "input[name='import[author]']", "value") == ["A. Writer"]
      assert element_attribute(html, "input[name='import[series]']", "value") == []

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end
  end

  describe "a refused submission" do
    test "keeps the metadata and the file and leaves nothing behind", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")
      long_title = String.duplicate("a", 600)

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: long_title)
        |> fill_in("Author", with: "A. Writer")
        |> upload("Audio file", source)
        |> submit()
        |> assert_has("#import-messages", text: "The upload was not accepted.")
        |> assert_has("#import-messages", text: "length must be less than or equal to 512")
        |> assert_has("input[name='import[title]']", value: long_title)

        # Bad metadata is refused before the file is consumed, so the file
        # is never asked for again.
        |> refute_has("#import-messages", text: "Select the file again")
        |> assert_has("p", text: "book.mp3")

      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0

      # the refused submission left nothing behind
      assert stored_files(storage_root) == []

      # the kept file is accepted once the metadata is corrected
      session
      |> fill_in("Title", with: "The Long Book")
      |> submit()

      assert_path(session, ~r{^/audiobooks/}, timeout: 2_000)

      assert [audiobook] = Library.list_audiobooks!().results
      assert audiobook.title == "The Long Book"
      assert Repo.aggregate(Oban.Job, :count) == 1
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

      # The unknown outcome is neither a refusal nor a request to send the
      # upload again.
      |> refute_has("#import-messages", text: "The upload was not accepted.")
      |> refute_has("#import-messages", text: "Select the file again and submit the upload.")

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
      # The file fails staging, so the acceptance ends on the form instead
      # of leaving it.
      source = Path.join(tmp_dir, "broken.mp3")
      File.write!(source, "this is not an mp3 recording")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> upload("Audio file", source)

      # The render the server sends when it answers the submission is the
      # pending state: the upload is not staged yet and the form is closed.
      html =
        Phoenix.LiveViewTest.render_submit(session.view, :submit, %{
          "import" => %{"title" => "The Long Book", "author" => "A. Writer"}
        })

      assert element_text(html, "#import-status") =~ "The upload is being accepted."
      assert element_attribute(html, "button[type=submit]", "disabled") != nil

      # The acceptance continues after the pending state, and the render
      # waits for it.
      rendered = Phoenix.LiveViewTest.render(session.view)
      assert element_text(rendered, "#import-messages") =~ "The upload was not accepted."

      assert element_text(rendered, "#import-messages") =~
               "That file could not be stored as an MP3 or M4A recording."
    end
  end

  describe "a refused acceptance" do
    test "shows the field error of a refused upload and asks for the file again", %{
      conn: conn,
      tmp_dir: tmp_dir,
      storage_root: storage_root
    } do
      source = MediaFixtures.mono_mp3(tmp_dir, "book.mp3")

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> upload("Audio file", source)

      socket = live_socket(session)

      {:noreply, pending} =
        New.handle_event(
          "submit",
          %{
            "import" => %{
              "mode" => "upload",
              "title" => "The Long Book",
              "author" => "A. Writer"
            }
          },
          socket
        )

      # The acceptance was asked for once.
      assert_received :accept_upload

      # A controlled rejection after the acceptance started: the action
      # refuses a cover URL of the approved snapshot.
      tampered =
        put_in(
          pending.assigns.accepted[:cover_image_url],
          "http://covers.example.invalid/book.jpg"
        )

      {:noreply, refused} = New.handle_info(:accept_upload, tampered)
      page = page_of(conn, refused)

      # The refusal lands on the field it names and in the summary.
      assert_has(page, "#import-messages", text: "The upload was not accepted.")
      assert_has(page, "#import-messages", text: "must be an HTTPS URL without credentials")

      assert_has(
        page,
        "input[name='import[cover_image_url]'][aria-invalid='true']"
      )

      assert_has(
        page,
        "input[name='import[cover_image_url]'][aria-describedby='cover-url-guidance cover-url-error']"
      )

      assert_has(page, "#cover-url-error", text: "must be an HTTPS URL without credentials")

      # The approved details stay editable.
      assert_has(page, "input[name='import[title]']", value: "The Long Book")
      assert_has(page, "input[name='import[author]']", value: "A. Writer")

      # The file was consumed before the refusal, so it is asked for again.
      assert_has(page, "#import-messages", text: "Select the file again and submit the upload.")

      # Nothing was committed, and the staged source was cleaned up.
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end

    test "shows the playlist error of a refused import and keeps the values", %{
      conn: conn,
      storage_root: storage_root
    } do
      playlist = "https://media.example.com/book/playlist.m3u8"

      session =
        conn
        |> visit("/imports/new")
        |> fill_in("Title", with: "The Long Book")
        |> fill_in("Author", with: "A. Writer")
        |> select("Source", option: "HLS playlist")
        |> fill_in("Playlist URL", with: playlist)

      socket = live_socket(session)

      {:noreply, pending} =
        New.handle_event(
          "submit",
          %{
            "import" => %{
              "mode" => "hls",
              "title" => "The Long Book",
              "author" => "A. Writer",
              "playlist_url" => playlist
            }
          },
          socket
        )

      # The acceptance was asked for once.
      assert_received :accept_hls

      # A controlled rejection after the acceptance started: the action
      # refuses a playlist URL of the approved snapshot.
      tampered =
        put_in(
          pending.assigns.accepted[:playlist_url],
          "http://media.example.com/book.m3u8"
        )

      {:noreply, refused} = New.handle_info(:accept_hls, tampered)
      page = page_of(conn, refused)

      # The refusal lands on the field it names and in the summary.
      assert_has(page, "#import-messages", text: "The import was not accepted.")
      assert_has(page, "#import-messages", text: "must be an HTTPS URL without credentials")

      assert_has(page, "input[name='import[playlist_url]'][aria-invalid='true']")

      assert_has(
        page,
        "input[name='import[playlist_url]'][aria-describedby='import_playlist_url-error-0']"
      )

      assert_has(
        page,
        "#import_playlist_url-error-0",
        text: "must be an HTTPS URL without credentials"
      )

      # The approved details stay editable and no file is asked for.
      assert_has(page, "input[name='import[title]']", value: "The Long Book")
      assert_has(page, "input[name='import[author]']", value: "A. Writer")
      refute_has(page, "#import-messages", text: "Select the file again")

      # Nothing was committed, and the reserved directory was cleaned up.
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
      assert stored_files(storage_root) == []
    end
  end

  describe "escaped and accessible messages" do
    test "escapes the submitted metadata and keeps it editable", %{conn: conn} do
      conn
      |> visit("/imports/new")
      |> fill_in("Title", with: "<script>alert(1)</script>")
      |> submit()
      |> assert_has("#import-messages", text: "is required")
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

  # The upload options are one narrow entry of the signed session. The test
  # sets it before the page is visited, so the view stages into its own
  # private directory.
  defp upload_session(conn, storage_root, max_upload_bytes \\ @byte_limit) do
    Phoenix.ConnTest.init_test_session(conn, %{
      "upload_storage" => %{"root" => storage_root, "max_upload_bytes" => max_upload_bytes}
    })
  end

  # The socket of the running page, so an event can be handled in the test
  # process and its self message stays under the control of the test.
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

  # The page a socket would show, as a page the PhoenixTest assertions can
  # read.
  defp page_of(conn, socket) do
    page = New.render(socket.assigns)
    html = Phoenix.LiveViewTest.rendered_to_string(page)

    with_type = Plug.Conn.put_resp_header(conn, "content-type", "text/html")
    sent = %{with_type | state: :sent, status: 200, resp_body: html}

    PhoenixTest.Static.build(sent)
  end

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

  # The stored files of the private storage root without the owner marker
  # of a reservation, so a staged recording is told apart from a reserved
  # directory.
  defp stored_media_files(root) do
    root
    |> stored_files()
    |> Enum.reject(&(Path.basename(&1) == ".sound-shelf-owner"))
  end
end
