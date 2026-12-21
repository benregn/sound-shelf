defmodule SoundShelf.Storage.ChapterBackupSweepTest do
  @moduledoc """
  The monthly backup sweep deletes only aged chapter-write artifacts inside
  owned book directories: backups age by the creation time in their name —
  never by the shared inode — temporaries by their own modification time,
  and masters, recent artifacts, foreign files and foreign directories stay
  exactly as they are.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Library.ChapterBackupSweepWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "backups age by the creation time in their name, never by the inode", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)
    backups = Path.join(book, ".pre-chapters")
    File.mkdir!(backups)

    old_backup = write_file(backups, backup_name("The Long Book", 31, "mp3"))
    recent_backup = write_file(backups, backup_name("The Long Book", 1, "mp3"))

    # The proof that the inode plays no role: the old-named backup is fresh
    # on disk yet swept, and the recent-named backup carries an ancient
    # modification time yet is kept — a hard link shares the original
    # master's inode, so aging by the inode would invert both outcomes.
    File.touch!(recent_backup, {{2020, 1, 1}, {0, 0, 0}})

    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(old_backup)
    assert File.exists?(recent_backup)
  end

  test "a backup created today on an old master survives the sweep", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    {master_reference, master_file} =
      publish_master(storage_root, root, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    # The master was imported long ago, so the backup hard link shares an
    # inode whose modification time is ancient. The backup was nevertheless
    # created today, and the creation time in its name is what counts.
    File.touch!(master_file, {{2020, 1, 1}, {0, 0, 0}})

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               master_reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root
             )

    backup_file = Path.join(storage_root, backup_path)
    assert File.read!(backup_file) == original_bytes

    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
    assert File.exists?(backup_file)
  end

  test "a master whose title carries the backup shape is never swept", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    # The backup shape is legal inside a book title, so the master of such
    # a book matches the backup pattern exactly. It still sits at the book
    # root — never inside the backup namespace — so it is never a
    # candidate, however old it is.
    title = "Story.pre-chapters-20240101T000000Z-123456"
    book = reserve_book(storage_root, title)
    master = write_file(book, title <> ".mp3")
    File.touch!(master, {{2020, 1, 1}, {0, 0, 0}})

    backups = Path.join(book, ".pre-chapters")
    File.mkdir!(backups)
    real_backup = write_file(backups, backup_name(title, 31, "mp3"))

    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    assert File.exists?(master)
    refute File.exists?(real_backup)
  end

  test "masters, malformed names and foreign files inside the backup namespace are kept", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)
    backups = Path.join(book, ".pre-chapters")
    File.mkdir!(backups)

    malformed = write_file(backups, "The Long Book.pre-chapters-not-a-timestamp.mp3")
    wrong_extension = write_file(backups, backup_name("The Long Book", 31, "txt"))
    short_suffix = write_file(backups, "The Long Book.pre-chapters-20240101T000000Z-123.mp3")
    master = write_file(book, "The Long Book.mp3")

    for path <- [malformed, wrong_extension, short_suffix, master] do
      File.touch!(path, {{2020, 1, 1}, {0, 0, 0}})
    end

    # A matching symlink is never a regular file, so it is never removed
    # even inside the backup namespace.
    symlink_name = backup_name("The Long Book", 31, "mp3")
    symlink = Path.join(backups, symlink_name)
    File.ln_s!(master, symlink)

    # A symlinked backup directory is never followed into foreign files.
    foreign = Path.join(root, "foreign")
    File.mkdir!(foreign)
    foreign_backup = write_file(foreign, backup_name("The Long Book", 31, "mp3"))

    linked_book = reserve_book(storage_root, "Linked Book")
    File.ln_s!(foreign, Path.join(linked_book, ".pre-chapters"))

    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)

    for kept <- [malformed, wrong_extension, short_suffix, master, symlink] do
      assert File.exists?(kept)
    end

    # The foreign file behind the symlinked directory is untouched, and the
    # second owned book contributes nothing.
    assert File.exists?(foreign_backup)
  end

  test "stale replacement temporaries and stable views are swept by their own age", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)
    uuid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    stale_temp = write_file(book, ".replace-#{uuid}.mp3")
    stale_metadata = write_file(book, ".replace-#{uuid}.mp3.ffmeta")
    fresh_temp = write_file(book, ".replace-eeeeeeee-bbbb-cccc-dddd-eeeeeeeeeeee.m4a")

    for path <- [stale_temp, stale_metadata] do
      File.touch!(path, {{2020, 1, 1}, {0, 0, 0}})
    end

    # The stable view is a hard link of the master, so its inode age is the
    # master's age — useless like the backup's. Its name carries the
    # creation time instead: an old-named view on a fresh inode is swept,
    # a recent-named view on an ancient inode is kept.
    old_view = write_file(book, ".stable-view-#{timestamp_days_ago(2)}-#{uuid}")
    recent_view = write_file(book, ".stable-view-#{timestamp_days_ago(0)}-#{uuid}")
    File.touch!(old_view, {{2038, 1, 1}, {0, 0, 0}})
    File.touch!(recent_view, {{2020, 1, 1}, {0, 0, 0}})

    # The fresh replacement temporary is recent by modification time and
    # stays, exactly like an active attempt.
    assert {:ok, 3} = Storage.sweep_chapter_backups(root: storage_root)

    refute File.exists?(stale_temp)
    refute File.exists?(stale_metadata)
    refute File.exists?(old_view)
    assert File.exists?(fresh_temp)
    assert File.exists?(recent_view)
  end

  test "an aged temporary of a live attempt survives the sweep", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish_master(storage_root, root, "mp3", "The Long Book")
    book = Path.dirname(master_file)
    test_pid = self()

    # The callback writes the temporary, reports and then blocks until the
    # test releases it — a live attempt whose temporary ages underneath it,
    # the laptop-sleep shape the review reproduced.
    produce = fn temporary ->
      File.write!(temporary, "chaptered audio")
      send(test_pid, {:attempt_live, temporary})

      receive do
        :release -> :ok
      end
    end

    task = Task.async(fn -> Storage.replace_master(reference, produce, root: storage_root) end)
    assert_receive {:attempt_live, temporary}, 1_000

    File.touch!(temporary, {{2020, 1, 1}, {0, 0, 0}})

    # The temporary is two days old by its inode, but the fresh in-progress
    # marker proves the attempt live, so the sweep touches nothing.
    marker = Path.join(book, ".replace-in-progress")
    assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
    assert File.exists?(temporary)
    assert File.exists?(marker)

    # Released, the attempt completes the replacement normally and both the
    # temporary and the marker are gone.
    send(task.pid, :release)
    assert {:ok, %{backup_path: _backup}} = Task.await(task)
    refute File.exists?(temporary)
    refute File.exists?(marker)
  end

  test "a stale in-progress marker is removed so a leak cannot jam the sweep", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    book = reserve_book(storage_root)
    uuid = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

    stale_temp = write_file(book, ".replace-#{uuid}.mp3")
    marker = write_file(book, ".replace-in-progress")

    for path <- [stale_temp, marker] do
      File.touch!(path, {{2020, 1, 1}, {0, 0, 0}})
    end

    # Both are days old, so the attempt is long dead: the marker is removed
    # with the temporary instead of protecting the leak forever.
    assert {:ok, 2} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(marker)
    refute File.exists?(stale_temp)
  end

  test "a directory without a valid owner marker is never swept", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    # The owned reservation creates the valid private root. Beside it a
    # foreign directory mimics a book directory, backup namespace included,
    # but its marker names another storage directory.
    _book = reserve_book(storage_root)

    foreign = storage_root |> Path.join("A. Writer") |> Path.join("Foreign")
    foreign_backups = Path.join(foreign, ".pre-chapters")
    File.mkdir_p!(foreign_backups)
    foreign_backup = write_file(foreign_backups, backup_name("Foreign", 31, "mp3"))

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
    backups = Path.join(book, ".pre-chapters")
    File.mkdir!(backups)
    old_backup = write_file(backups, backup_name("The Long Book", 31, "mp3"))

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

  # Publishes one real master through the owned storage and returns the
  # typed master reference with the absolute path.
  # Publishes one real master through the owned storage.
  defp publish_master(storage_root, root, extension, title) do
    fixture = MediaFixtures.audio(root, extension, codec_for(extension))
    publish_fixture_master!(storage_root, fixture, extension, title)
  end

  defp codec_for("mp3"), do: "libmp3lame"
  defp codec_for("m4a"), do: "aac"

  # A strict backup name whose creation timestamp is the given number of
  # days in the past.
  defp backup_name(stem, days_ago, extension) do
    stem <> ".pre-chapters-" <> timestamp_days_ago(days_ago) <> "-123456." <> extension
  end

  defp timestamp_days_ago(days) do
    DateTime.utc_now()
    |> DateTime.shift(day: -days)
    |> Calendar.strftime("%Y%m%dT%H%M%SZ")
  end

  defp write_file(directory, name) do
    path = Path.join(directory, name)
    File.write!(path, "backup")
    path
  end
end
