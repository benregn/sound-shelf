defmodule SoundShelfWeb.Api.HlsSubmissionTest do
  @moduledoc """
  `POST /api/audiobooks` — the JSON:API submission of an approved HLS import.

  The submission is itself the trusted caller of the HLS acceptance: the
  server makes the reservation, and the record and its import job commit
  together. A refused submission enqueues nothing and leaves no directory
  behind, and no request can choose the identity, the state or the storage
  of the import.
  """

  use SoundShelfWeb.ConnCase, async: false

  alias SoundShelf.Library
  alias SoundShelf.Repo

  @playlist_url "https://media.example.com/book/playlist.m3u8"

  # The root the test clears, written out here rather than read back from the
  # configuration: a literal inside the project's tmp directory cannot become
  # a real library, whatever the environment exports. The configuration must
  # agree with it, so an override fails the test instead of widening the
  # deletion.
  @storage_root Path.expand(
                  "../../../tmp/test-storage-" <> (System.get_env("MIX_TEST_PARTITION") || "0"),
                  __DIR__
                )

  setup do
    # The submission reserves on the configured root — a request cannot name
    # its own — so every case starts from an empty root.
    configured = Application.get_env(:sound_shelf, SoundShelf.Storage, [])[:root]

    assert Path.expand(configured) == @storage_root

    @storage_root |> Path.dirname() |> File.mkdir_p!()
    File.rm_rf!(@storage_root)

    {:ok, storage_root: @storage_root}
  end

  test "accepts the approved HLS import and commits its import job", %{
    conn: conn,
    storage_root: storage_root
  } do
    conn =
      submit(conn, %{
        "title" => "The Long Book",
        "author" => "A. Writer",
        "series" => nil,
        "source_url" => "https://example.com/books/the-long-book",
        "cover_image_url" => nil,
        "playlist_url" => @playlist_url
      })

    assert conn.status == 201
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    %{"data" => data} = Jason.decode!(conn.resp_body)
    assert data["type"] == "audiobooks"

    [audiobook] = Library.list_audiobooks!().results
    assert data["id"] == audiobook.id
    assert audiobook.acquisition_kind == :hls
    assert audiobook.playlist_url == @playlist_url

    # the response is the same fixed status projection as the read route
    assert data["attributes"] == %{
             "state" => "processing",
             "execution_status" => %{
               "status" => "queued",
               "activity" => nil,
               "last_error" => nil
             },
             "activity" => nil,
             "audio_error" => nil,
             "cover_warning" => nil,
             "web_path" => "/audiobooks/#{audiobook.id}"
           }

    # the record owns the reservation the server made
    assert storage_root |> Path.join(audiobook.storage_directory) |> File.exists?()

    # exactly one committed import job, carrying only the audiobook ID
    assert [job] = Repo.all(Oban.Job)
    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.state == "available"
    assert job.args == %{"audiobook_id" => audiobook.id}

    # and the read route answers the same audiobook
    conn = get(build_conn(), ~p"/api/audiobooks/#{audiobook.id}")
    assert conn.status == 200
  end

  test "a missing playlist URL is a JSON:API error and leaves nothing behind", %{
    conn: conn,
    storage_root: storage_root
  } do
    conn = submit(conn, %{"title" => "The Long Book", "author" => "A. Writer"})

    assert conn.status in 400..499
    assert ["application/vnd.api+json"] = get_resp_header(conn, "content-type")

    %{"errors" => [error | _rest]} = Jason.decode!(conn.resp_body)
    assert error["status"] == "400"

    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0
    refute File.exists?(storage_root)
  end

  test "a playlist URL that is not HTTPS is refused and leaves nothing behind", %{
    conn: conn,
    storage_root: storage_root
  } do
    conn =
      submit(conn, %{
        "title" => "The Long Book",
        "author" => "A. Writer",
        "playlist_url" => "http://media.example.com/book/playlist.m3u8"
      })

    assert conn.status in 400..499

    %{"errors" => [error | _rest]} = Jason.decode!(conn.resp_body)
    assert error["status"] == "400"

    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0
    refute File.exists?(storage_root)
  end

  test "a client cannot choose the identity, the state or the storage", %{
    conn: conn,
    storage_root: storage_root
  } do
    smuggled_id = Ash.UUIDv7.generate()

    metadata = %{
      "title" => "The Long Book",
      "author" => "A. Writer",
      "playlist_url" => @playlist_url
    }

    # an id beside the resource is refused by the request document, and so
    # is every field inside the attributes that is not one of the six public
    # inputs — including `reservation`, a private argument the parser can
    # never reach, and `storage_root`, which this action does not take at all
    refused_documents =
      [
        %{"data" => metadata |> metadata_resource() |> Map.put("id", smuggled_id)}
      ] ++
        for smuggled <- [
              %{"id" => smuggled_id},
              %{"state" => "ready"},
              %{"acquisition_kind" => "upload"},
              %{"storage_directory" => "Outside/Root"},
              %{"upload_path" => "Outside/Root/source.mp3"},
              %{
                "reservation" => %{
                  "audiobook_id" => smuggled_id,
                  "storage_directory" => "Outside/Root"
                }
              },
              %{"storage_root" => "/tmp"}
            ] do
          %{
            "data" => %{
              "type" => "audiobooks",
              "attributes" => Map.merge(metadata, smuggled)
            }
          }
        end

    for document <- refused_documents do
      refused = post_document(conn, document)

      assert refused.status in 400..499, "#{inspect(document)} was not refused"

      assert %{"errors" => [_error | _rest]} = Jason.decode!(refused.resp_body)
    end

    # nothing was accepted, committed or reserved
    assert Library.list_audiobooks!().results == []
    assert Repo.aggregate(Oban.Job, :count) == 0
    refute File.exists?(storage_root)
  end

  defp metadata_resource(attributes) do
    %{"type" => "audiobooks", "attributes" => attributes}
  end

  defp submit(conn, attributes) do
    post_document(conn, %{"data" => metadata_resource(attributes)})
  end

  defp post_document(conn, document) do
    conn
    |> put_req_header("content-type", "application/vnd.api+json")
    |> put_req_header("accept", "application/vnd.api+json")
    |> post(~p"/api/audiobooks", Jason.encode!(document))
  end
end
