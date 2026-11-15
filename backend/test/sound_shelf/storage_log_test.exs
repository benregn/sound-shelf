defmodule SoundShelf.StorageLogTest do
  @moduledoc """
  Log-capturing storage tests.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  storage tests stay in `SoundShelf.StorageTest`.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "validation failure wins over close and cleanup failures without deleting siblings", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:ok, sibling} = Storage.stage_upload(upload, metadata, options)
    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)
    sibling_sentinel = sibling_source |> Path.dirname() |> Path.join("sibling-sentinel")
    outside_sentinel = Path.join(root, "outside-sentinel")
    File.write!(sibling_sentinel, "preserve sibling")
    File.write!(outside_sentinel, "preserve outside")

    failed_book = Path.join(storage_root, "Author/Book (1)")
    unexpected = Path.join(failed_book, "unexpected")
    parent = self()
    size = File.stat!(input).size

    log =
      capture_log(fn ->
        assert {:error, :upload_too_large} =
                 Storage.stage_upload(upload, metadata,
                   root: storage_root,
                   max_upload_bytes: size - 1,
                   copy_read_fun: fn source, bytes ->
                     File.write!(unexpected, "preserve unowned file")
                     IO.binread(source, bytes)
                   end,
                   copy_source_close_fun: recording_close(parent, :source, true),
                   copy_target_close_fun: recording_close(parent, :target, false)
                 )
      end)

    assert_receive {:storage_handle_closed, :target, :ok}
    assert_receive {:storage_handle_closed, :source, :ok}
    assert log =~ "upload_staging_cleanup_failed"
    assert log =~ "reason=upload_too_large"
    refute log =~ "eio"
    assert File.read!(unexpected) == "preserve unowned file"
    assert failed_book |> Path.join(".sound-shelf-owner") |> File.regular?()
    refute failed_book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
    assert File.read!(sibling_source) == sibling_bytes
    assert File.read!(sibling_sentinel) == "preserve sibling"
    assert File.read!(outside_sentinel) == "preserve outside"
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
  end

  test "a late directory sync failure keeps its primary error when cleanup is refused", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    book_path = Path.join(storage_root, "Author/Book")

    sync_fun = fn path ->
      if path == book_path do
        path |> Path.join("unexpected") |> File.write!("preserve unowned file")
        {:error, :sync_failed}
      else
        :ok
      end
    end

    log =
      capture_log(fn ->
        assert {:error, :sync_failed} =
                 Storage.stage_upload(
                   upload,
                   %{author: "Author", title: "Book"},
                   Keyword.put(options, :sync_directory_fun, sync_fun)
                 )
      end)

    assert log =~ "upload_staging_cleanup_failed"
    assert log =~ "reason=sync_failed"
    assert book_path |> Path.join("unexpected") |> File.read!() == "preserve unowned file"
    assert book_path |> Path.join(".sound-shelf-owner") |> File.regular?()
    refute book_path |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
  end

  defp recording_close(parent, handle, fail?) do
    fn file ->
      result = File.close(file)
      send(parent, {:storage_handle_closed, handle, result})
      if fail? and result == :ok, do: {:error, :eio}, else: result
    end
  end
end
