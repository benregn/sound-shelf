defmodule SoundShelf.HLS.ProducerLogTest do
  @moduledoc """
  Log-capturing tests for the standalone HLS producer.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  producer tests stay in `SoundShelf.HLS.ProducerTest`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.HLS
  alias SoundShelf.HLS.Client
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @playlist_url "https://media.test/v1/playlist"
  @segment_base "https://cdn.test/"
  @key :binary.copy(<<0x2A>>, 16)
  @iv :binary.copy(<<0x5C>>, 16)

  setup do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    :ok
  end

  test "removes the produced source when the completion is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    for {codec, extension} <- [{:mp3, "mp3"}, {:aac, "m4a"}] do
      segments = MediaFixtures.mpegts_segments(root, "unfinishable-#{extension}", codec, 5)
      stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())
      reservation = reserve!(storage_root, "Refused Completion #{extension}")

      log =
        capture_log(fn ->
          assert {:error, :command_failed} =
                   HLS.acquire(reservation, @playlist_url,
                     root: storage_root,
                     storage_opts: [probe: [executable: "/nonexistent/ffprobe"]]
                   )
        end)

      refute log =~ "hls_cleanup_failed"
      book = Path.join(storage_root, reservation.storage_directory)
      assert File.ls!(book) == [".sound-shelf-owner"]
    end
  end

  test "a raising playlist request crashes the acquisition and leaves the owned attempt", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    Req.Test.stub(self(), fn _conn ->
      raise "playlist step bug token=secret-marker"
    end)

    reservation = reserve!(storage_root, "Raising Playlist")

    # A raised request step is a bug: it unwinds the acquisition with the
    # original exception instead of a routine request_failed. The attempt
    # directory stays behind as owned scratch; a retried acquisition
    # allocates a fresh attempt, and nothing adopts or reaps the old one.
    # The producer itself logs nothing.
    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/playlist step bug/, fn ->
          HLS.acquire(reservation, @playlist_url, root: storage_root)
        end
      end)

    refute log =~ "secret-marker"
    book = Path.join(storage_root, reservation.storage_directory)
    assert book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
  end

  test "a raising segment request crashes the acquisition and leaves the owned attempt", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    segments = MediaFixtures.mpegts_segments(root, "raise-seg", :mp3, 2)
    playlist = segments |> absolute() |> MediaFixtures.media_playlist()

    Req.Test.stub(self(), fn conn ->
      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, playlist)
        "/" <> _segment -> raise "segment step bug token=secret-marker"
      end
    end)

    reservation = reserve!(storage_root, "Raising Segment")

    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/segment step bug/, fn ->
          HLS.acquire(reservation, @playlist_url, root: storage_root)
        end
      end)

    refute log =~ "secret-marker"
    book = Path.join(storage_root, reservation.storage_directory)
    assert book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
  end

  test "a raising key request crashes the acquisition and leaves the owned attempt", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    segments = MediaFixtures.mpegts_segments(root, "raise-key", :mp3, 2)

    playlist =
      segments
      |> absolute()
      |> MediaFixtures.media_playlist({@segment_base <> "key.bin", @key, @iv})

    Req.Test.stub(self(), fn conn ->
      case conn.request_path do
        "/v1/playlist" -> Req.Test.text(conn, playlist)
        "/key.bin" -> raise "key step bug token=secret-marker"
        "/" <> _segment -> Plug.Conn.resp(conn, :ok, "unreached")
      end
    end)

    reservation = reserve!(storage_root, "Raising Key")

    log =
      capture_log(fn ->
        assert_raise RuntimeError, ~r/key step bug/, fn ->
          HLS.acquire(reservation, @playlist_url, root: storage_root)
        end
      end)

    refute log =~ "secret-marker"
    book = Path.join(storage_root, reservation.storage_directory)
    assert book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
  end

  test "keeps a file that the producer did not create", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    parent = self()

    chmod = fn path, mode ->
      sentinel = Path.join(path, "input.ts")
      File.write!(sentinel, "not created by the producer")
      send(parent, {:sentinel, sentinel})
      File.chmod(path, mode)
    end

    segments = MediaFixtures.mpegts_segments(root, "occupied", :mp3, 5)
    stub_source(segments, segments |> absolute() |> MediaFixtures.media_playlist())
    reservation = reserve!(storage_root, "Existing Scratch")

    log =
      capture_log(fn ->
        assert {:error, :scratch_failed} =
                 HLS.acquire(reservation, @playlist_url,
                   root: storage_root,
                   storage_opts: [source_chmod_fun: chmod]
                 )
      end)

    assert log =~ "hls_cleanup_failed"
    assert_receive {:sentinel, sentinel}
    assert File.read!(sentinel) == "not created by the producer"
  end

  defp reserve!(storage_root, title) do
    {:ok, reservation} =
      Storage.reserve_audiobook(%{author: "A. Writer", title: title}, root: storage_root)

    reservation
  end

  # The client accepts any HTTPS host, so the generated references become
  # absolute URLs on the synthetic segment host.
  defp absolute(segments) do
    Enum.map(segments, &%{&1 | reference: @segment_base <> &1.reference})
  end

  defp stub_source(segments, playlist, extra \\ %{}) do
    routes =
      segments
      |> Map.new(fn segment -> {"/" <> segment.reference, segment.body} end)
      |> Map.put("/v1/playlist", playlist)
      |> Map.merge(extra)

    Req.Test.stub(self(), fn conn ->
      case Map.fetch(routes, conn.request_path) do
        {:ok, :missing} ->
          conn |> Plug.Conn.put_status(:not_found) |> Plug.Conn.resp(:not_found, "missing")

        {:ok, body} ->
          Plug.Conn.resp(conn, :ok, body)

        :error ->
          conn |> Plug.Conn.put_status(:not_found) |> Plug.Conn.resp(:not_found, "missing")
      end
    end)
  end
end
