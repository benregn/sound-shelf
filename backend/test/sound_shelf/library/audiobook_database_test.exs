defmodule SoundShelf.Library.AudiobookDatabaseTest do
  @moduledoc """
  The database is the last line of defence for the audiobook invariants.

  These tests write rows directly, bypassing the resource, so they show what
  the database itself enforces.
  """

  use SoundShelf.DataCase, async: true

  alias SoundShelf.Library
  alias SoundShelf.Repo

  @default_row %{
    title: "The Long Book",
    author: "A. Writer",
    series: nil,
    source_url: nil,
    cover_image_url: nil,
    cover_path: nil,
    acquisition_kind: "upload",
    playlist_url: nil,
    upload_path: "A. Writer/The Long Book/source.m4a",
    activity: nil,
    last_error: nil,
    cover_error: nil,
    storage_directory: "A. Writer/The Long Book",
    master_path: nil,
    state: "processing"
  }

  describe "the check constraints the table keeps" do
    test "keeps the checks that earn their place" do
      assert check_constraints() == [
               "audiobooks_acquisition_kind_known",
               "audiobooks_activity_known",
               "audiobooks_author_not_blank",
               "audiobooks_cover_image_url_bounded",
               "audiobooks_cover_path_owned",
               "audiobooks_cover_path_relative",
               "audiobooks_hls_source_owned",
               "audiobooks_master_path_published",
               "audiobooks_master_path_relative",
               "audiobooks_playlist_url_bounded",
               "audiobooks_playlist_url_kind",
               "audiobooks_state_known",
               "audiobooks_storage_directory_relative",
               "audiobooks_title_not_blank",
               "audiobooks_upload_path_relative",
               "audiobooks_upload_path_retained"
             ]
    end

    test "stores the optional playlist URL of an HLS audiobook" do
      columns = columns()

      assert "playlist_url" in columns
      assert "cover_image_url" in columns
      assert "cover_path" in columns
    end
  end

  describe "required columns" do
    test "rejects a blank title" do
      assert_raise Postgrex.Error, ~r/audiobooks_title_not_blank/, fn ->
        insert_row(%{title: "   "})
      end
    end

    test "rejects a blank author" do
      assert_raise Postgrex.Error, ~r/audiobooks_author_not_blank/, fn ->
        insert_row(%{author: ""})
      end
    end
  end

  describe "path invariants" do
    test "rejects an absolute storage directory" do
      assert_raise Postgrex.Error, ~r/audiobooks_storage_directory_relative/, fn ->
        insert_row(%{storage_directory: "/A. Writer/The Long Book"})
      end
    end

    test "rejects a storage directory that climbs out of the storage root" do
      assert_raise Postgrex.Error, ~r/audiobooks_storage_directory_relative/, fn ->
        insert_row(%{storage_directory: "A. Writer/../../etc"})
      end
    end

    test "rejects a master reference that climbs out of the storage root" do
      assert_raise Postgrex.Error, ~r/audiobooks_master_path_relative/, fn ->
        insert_row(%{master_path: "../The Long Book.m4a"})
      end
    end

    test "rejects a storage directory with a current directory segment" do
      assert_raise Postgrex.Error, ~r/audiobooks_storage_directory_relative/, fn ->
        insert_row(%{storage_directory: "A. Writer/./The Long Book"})
      end
    end

    test "rejects a storage directory with an empty segment" do
      assert_raise Postgrex.Error, ~r/audiobooks_storage_directory_relative/, fn ->
        insert_row(%{storage_directory: "A. Writer//The Long Book"})
      end
    end

    test "rejects a master reference with a current directory segment" do
      assert_raise Postgrex.Error, ~r/audiobooks_master_path_relative/, fn ->
        insert_row(%{master_path: "A. Writer/./The Long Book.m4a"})
      end
    end

    test "rejects a master reference with an empty segment" do
      assert_raise Postgrex.Error, ~r/audiobooks_master_path_relative/, fn ->
        insert_row(%{master_path: "A. Writer//The Long Book.m4a"})
      end
    end

    test "rejects an absolute source reference" do
      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_relative/, fn ->
        insert_row(%{upload_path: "/A. Writer/The Long Book/source.m4a"})
      end
    end

    test "rejects a source reference that climbs out of the storage root" do
      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_relative/, fn ->
        insert_row(%{upload_path: "A. Writer/../../etc/passwd"})
      end
    end

    test "rejects a source reference with an empty segment" do
      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_relative/, fn ->
        insert_row(%{upload_path: "A. Writer//source.m4a"})
      end
    end
  end

  describe "known values" do
    test "rejects an unknown state" do
      assert_raise Postgrex.Error, ~r/audiobooks_state_known/, fn ->
        insert_row(%{state: "publishing"})
      end
    end

    test "rejects an unknown acquisition kind" do
      assert_raise Postgrex.Error, ~r/audiobooks_acquisition_kind_known/, fn ->
        insert_row(%{acquisition_kind: "streaming"})
      end
    end

    test "rejects an unknown activity" do
      assert_raise Postgrex.Error, ~r/audiobooks_activity_known/, fn ->
        insert_row(%{activity: "sleeping"})
      end
    end
  end

  describe "unique paths" do
    test "rejects a second audiobook in the same storage directory" do
      insert_row()

      assert_raise Postgrex.Error, ~r/audiobooks_unique_storage_directory_index/, fn ->
        insert_row(%{title: "Another Book"})
      end
    end

    test "rejects a second audiobook publishing the same master" do
      insert_row(%{master_path: "A. Writer/The Long Book/The Long Book.m4a"})

      assert_raise Postgrex.Error, ~r/audiobooks_unique_master_path_index/, fn ->
        insert_row(%{
          title: "Another Book",
          storage_directory: "A. Writer/Another Book",
          master_path: "A. Writer/The Long Book/The Long Book.m4a"
        })
      end
    end
  end

  describe "source retention" do
    test "rejects an unfinished audiobook without a source reference" do
      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_retained/, fn ->
        insert_row(%{upload_path: nil})
      end
    end

    test "rejects clearing the source reference of a processing audiobook" do
      id = insert_row()

      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_retained/, fn ->
        Repo.query!("UPDATE audiobooks SET upload_path = NULL WHERE id = $1", [id])
      end
    end

    test "rejects clearing the source reference of a failed audiobook" do
      id = insert_row(%{state: "failed"})

      assert_raise Postgrex.Error, ~r/audiobooks_upload_path_retained/, fn ->
        Repo.query!("UPDATE audiobooks SET upload_path = NULL WHERE id = $1", [id])
      end
    end

    test "allows clearing the source reference of a ready audiobook" do
      id = insert_row(%{state: "ready", master_path: "A. Writer/The Long Book/The Long Book.m4a"})

      Repo.query!("UPDATE audiobooks SET upload_path = NULL WHERE id = $1", [id])

      audiobook = Library.get_audiobook!(id)
      assert audiobook.state == :ready
      assert audiobook.upload_path == nil
    end
  end

  describe "the acquisition kind" do
    test "keeps an HLS audiobook without a source reference" do
      id =
        insert_row(%{
          acquisition_kind: "hls",
          playlist_url: "https://media.example.com/book/playlist.m3u8",
          upload_path: nil
        })

      audiobook = Library.get_audiobook!(id)
      assert audiobook.acquisition_kind == :hls
      assert audiobook.state == :processing
      assert audiobook.upload_path == nil
    end

    test "rejects an HLS audiobook without a playlist URL" do
      assert_raise Postgrex.Error, ~r/audiobooks_playlist_url_kind/, fn ->
        insert_row(%{acquisition_kind: "hls", upload_path: nil})
      end
    end

    test "rejects an upload audiobook with a playlist URL" do
      assert_raise Postgrex.Error, ~r/audiobooks_playlist_url_kind/, fn ->
        insert_row(%{playlist_url: "https://media.example.com/book/playlist.m3u8"})
      end
    end

    test "bounds a stored playlist URL" do
      assert_raise Postgrex.Error, ~r/audiobooks_playlist_url_bounded/, fn ->
        insert_row(%{
          acquisition_kind: "hls",
          playlist_url: String.duplicate("x", 2049),
          upload_path: nil
        })
      end
    end

    test "rejects an HLS source outside the audiobook directory" do
      assert_raise Postgrex.Error, ~r/audiobooks_hls_source_owned/, fn ->
        insert_row(%{
          acquisition_kind: "hls",
          playlist_url: "https://media.example.com/book/playlist.m3u8",
          upload_path: "A. Writer/Another Book/source.m4a"
        })
      end
    end

    test "keeps an HLS source inside the audiobook directory" do
      id =
        insert_row(%{
          acquisition_kind: "hls",
          playlist_url: "https://media.example.com/book/playlist.m3u8",
          upload_path: "A. Writer/The Long Book/.source-1234/source.m4a"
        })

      audiobook = Library.get_audiobook!(id)
      assert audiobook.upload_path == "A. Writer/The Long Book/.source-1234/source.m4a"
    end
  end

  describe "cover persistence constraints" do
    test "bounds a stored cover URL" do
      assert_raise Postgrex.Error, ~r/audiobooks_cover_image_url_bounded/, fn ->
        insert_row(%{cover_image_url: String.duplicate("x", 2049)})
      end
    end

    test "rejects an absolute cover path" do
      assert_raise Postgrex.Error, ~r/audiobooks_cover_path_(relative|owned)/, fn ->
        insert_row(%{cover_path: "/A. Writer/The Long Book/cover.jpg"})
      end
    end

    test "rejects a cover path that escapes its book directory" do
      assert_raise Postgrex.Error, ~r/audiobooks_cover_path_owned/, fn ->
        insert_row(%{cover_path: "A. Writer/Another Book/cover.jpg"})
      end
    end

    test "rejects a sibling directory that shares the book-directory prefix" do
      assert_raise Postgrex.Error, ~r/audiobooks_cover_path_owned/, fn ->
        insert_row(%{cover_path: "A. Writer/The Long Book-other/cover.jpg"})
      end
    end

    test "rejects traversal beneath the book-directory prefix" do
      assert_raise Postgrex.Error, ~r/audiobooks_cover_path_relative/, fn ->
        insert_row(%{cover_path: "A. Writer/The Long Book/../cover.jpg"})
      end
    end

    test "allows an owned relative cover path" do
      id = insert_row(%{cover_path: "A. Writer/The Long Book/cover.jpg"})
      assert Library.get_audiobook!(id).cover_path == "A. Writer/The Long Book/cover.jpg"
    end
  end

  describe "the artwork warning column" do
    test "keeps a warning without an artwork file reference" do
      id = insert_row(%{cover_error: "artwork unsupported"})

      audiobook = Library.get_audiobook!(id)
      assert audiobook.cover_error == "artwork unsupported"
      assert audiobook.state == :processing
    end

    test "keeps the warning when the audiobook becomes ready" do
      id =
        insert_row(%{
          cover_error: "artwork unsupported",
          state: "ready",
          master_path: "A. Writer/The Long Book/The Long Book.m4a"
        })

      audiobook = Library.get_audiobook!(id)
      assert audiobook.state == :ready
      assert audiobook.cover_error == "artwork unsupported"
    end
  end

  describe "published master" do
    test "rejects a ready audiobook without a master" do
      assert_raise Postgrex.Error, ~r/audiobooks_master_path_published/, fn ->
        insert_row(%{state: "ready"})
      end
    end
  end

  defp check_constraints do
    %{rows: rows} =
      Repo.query!(
        "SELECT conname FROM pg_constraint " <>
          "WHERE conrelid = 'audiobooks'::regclass AND contype = 'c' ORDER BY conname"
      )

    List.flatten(rows)
  end

  defp columns do
    %{rows: rows} =
      Repo.query!(
        "SELECT column_name FROM information_schema.columns " <>
          "WHERE table_name = 'audiobooks' AND table_schema = 'public'"
      )

    List.flatten(rows)
  end

  defp insert_row(overrides \\ %{}) do
    row = Map.merge(@default_row, overrides)
    columns = Map.keys(row)

    {placeholders, values} =
      columns
      |> Enum.with_index(1)
      |> Enum.map(fn {column, index} -> {"$#{index}", Map.fetch!(row, column)} end)
      |> Enum.unzip()

    %{rows: [[id]]} =
      Repo.query!(
        "INSERT INTO audiobooks (#{Enum.join(columns, ", ")}) " <>
          "VALUES (#{Enum.join(placeholders, ", ")}) RETURNING id",
        values
      )

    id
  end
end
