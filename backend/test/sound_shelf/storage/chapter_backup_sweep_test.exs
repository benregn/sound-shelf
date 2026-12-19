defmodule SoundShelf.Storage.ChapterBackupSweepTest do
  @moduledoc """
  The monthly backup sweep deletes only old pre-chapters backups inside
  owned book directories: recent backups, masters, foreign files and
  foreign directories stay exactly as they are.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Storage
  alias SoundShelf.Storage.ChapterBackupSweepWorker

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "old backups are removed while recent backups, masters and other files are kept", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)

    old_backup = write_file(book, "The Long Book.pre-chapters-20240101T000000Z-123456.mp3")
    recent_backup = write_file(book, "The Long Book.pre-chapters-20250101T000000Z-654321.mp3")
    master = write_file(book, "The Long Book.mp3")
    cover = write_file(book, "cover.jpg")
    malformed = write_file(book, "The Long Book.pre-chapters-not-a-timestamp.mp3")
    wrong_extension = write_file(book, "The Long Book.pre-chapters-20240101T000000Z-123456.txt")
    short_suffix = write_file(book, "The Long Book.pre-chapters-20240101T000000Z-123.mp3")

    for path <- [old_backup, master, cover, malformed, wrong_extension, short_suffix] do
      File.touch!(path, {{2020, 1, 1}, {0, 0, 0}})
    end

    # A matching symlink is never a regular file, so it is never removed
    # even inside an owned directory.
    symlink = Path.join(book, "The Long Book.pre-chapters-20240101T000000Z-999999.mp3")
    File.ln_s!(master, symlink)

    # A second owned book contributes its own old backup to the count.
    other = reserve_book(storage_root, "Another Book")
    other_old = write_file(other, "Another Book.pre-chapters-20240101T000000Z-123456.m4a")
    File.touch!(other_old, {{2020, 1, 1}, {0, 0, 0}})

    assert {:ok, 2} = Storage.sweep_chapter_backups(root: storage_root)

    refute File.exists?(old_backup)
    refute File.exists?(other_old)

    for kept <- [recent_backup, master, cover, malformed, wrong_extension, short_suffix] do
      assert File.exists?(kept)
    end

    assert File.exists?(symlink)
  end

  test "a directory without a valid owner marker is never swept", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    # The owned reservation creates the valid private root. Beside it a
    # foreign directory mimics a book directory, marker included, but its
    # marker names another storage directory.
    _book = reserve_book(storage_root)

    foreign = storage_root |> Path.join("A. Writer") |> Path.join("Foreign")
    File.mkdir_p!(foreign)
    foreign_backup = write_file(foreign, "Foreign.pre-chapters-20240101T000000Z-123456.mp3")
    File.touch!(foreign_backup, {{2020, 1, 1}, {0, 0, 0}})

    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
    assert File.exists?(foreign_backup)

    # Even a copied valid marker does not make the directory owned: its
    # storage directory does not match the directory it sits in.
    book_path = Path.join(storage_root, "A. Writer/The Long Book")
    marker = book_path |> Path.join(".sound-shelf-owner") |> File.read!()
    foreign_marker = Path.join(foreign, ".sound-shelf-owner")
    File.write!(foreign_marker, marker)

    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
    assert File.exists?(foreign_backup)
  end

  test "a missing storage root sweeps nothing", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
  end

  test "the worker runs the sweep and refuses job arguments", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)
    old_backup = write_file(book, "The Long Book.pre-chapters-20240101T000000Z-123456.mp3")
    File.touch!(old_backup, {{2020, 1, 1}, {0, 0, 0}})

    job = %Oban.Job{args: %{}}
    assert :ok = ChapterBackupSweepWorker.perform(job, root: storage_root)
    refute File.exists?(old_backup)

    assert {:error, :invalid_arguments} =
             ChapterBackupSweepWorker.perform(%Oban.Job{args: %{"root" => storage_root}})
  end

  # Reserves one owned book directory through the real storage and returns
  # its absolute path.
  defp reserve_book(storage_root, title \\ "The Long Book") do
    assert {:ok, reference} =
             Storage.reserve_audiobook(
               %{author: "A. Writer", title: title},
               root: storage_root
             )

    Path.join(storage_root, reference.storage_directory)
  end

  defp write_file(book_path, name) do
    path = Path.join(book_path, name)
    File.write!(path, "backup")
    path
  end
end
