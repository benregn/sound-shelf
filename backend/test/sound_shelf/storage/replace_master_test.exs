defmodule SoundShelf.Storage.ReplaceMasterTest do
  @moduledoc """
  Fault-injection coverage of the replacement ordering: the backup is
  durable before the master is replaced, a failure before the rename keeps
  no orphan backup, and a failed sync after the rename is the distinct
  post-replacement outcome.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "a failed directory sync before the rename keeps no orphan backup", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)
    backups = backup_directory(master_file)

    # The first directory sync — the one that makes the freshly linked
    # backup durable — fails, so the replacement never happens and the
    # backup link is removed again.
    sync_fun = counting_sync_fun(fail_at: 1)

    assert {:error, :sync_failed} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []
  end

  test "a failed book sync before the rename keeps no orphan backup", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)
    backups = backup_directory(master_file)

    # The second directory sync — the book directory carrying the backup
    # namespace itself — fails before the rename.
    sync_fun = counting_sync_fun(fail_at: 2)

    assert {:error, :sync_failed} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []
  end

  test "a failed rename after the backup link keeps no orphan backup", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)
    book = Path.dirname(master_file)
    backups = backup_directory(master_file)

    # The injected sync removes the temporary when it runs, so the rename
    # afterwards fails: the backup link exists already and is removed again,
    # because the master path still names the same inode.
    sync_fun =
      counting_sync_fun(
        effect: fn ->
          book
          |> File.ls!()
          |> Enum.filter(&String.starts_with?(&1, ".replace-"))
          |> Enum.map(&Path.join(book, &1))
          |> Enum.each(&File.rm!/1)
        end
      )

    assert {:error, :replace_failed} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []
  end

  test "a failed directory sync after the rename is the distinct post-replacement outcome", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)
    backups = backup_directory(master_file)

    # The third directory sync runs after the rename, so the replacement
    # already happened: the outcome must be distinct from any
    # pre-replacement failure, the master carries the new bytes and the
    # backup exists.
    sync_fun = counting_sync_fun(fail_at: 3)

    assert {:error, :post_replace_sync_failed} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(master_file) == "chaptered audio"
    assert [backup] = File.ls!(backups)
    assert backups |> Path.join(backup) |> File.read!() == original_bytes
  end

  test "a successful replace syncs the backup before the rename and returns the backup path", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)

    sync_fun = counting_sync_fun()

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    # Exactly three directory syncs: the backup namespace, the book
    # directory before the rename and the book directory after it.
    assert Process.get(:sync_count) == 3

    assert backup_path =~ ~r/\.pre-chapters\/The Long Book\.pre-chapters-\d{8}T\d{6}Z-\d{6}\.mp3$/
    backup_file = Path.join(storage_root, backup_path)
    assert File.read!(backup_file) == original_bytes
    assert File.read!(master_file) == "chaptered audio"
  end

  test "a successful restore consumes the backup and syncs both changed directories", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)
    backups = backup_directory(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root
             )

    backup_file = Path.join(storage_root, backup_path)
    Process.put(:sync_count, 0)
    sync_fun = counting_sync_fun()

    assert {:ok, %{restored_backup_path: restored_path}} =
             Storage.restore_master_backup(
               reference,
               fn path ->
                 assert path == backup_file
                 assert File.read!(path) == original_bytes
                 :ok
               end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    # The backup namespace and the book directory are synced before the
    # rename, and both are synced after it because the rename changes both.
    assert Process.get(:sync_count) == 4
    assert restored_path == backup_path
    assert File.read!(master_file) == original_bytes
    refute File.exists?(backup_file)
    assert File.ls!(backups) == []
  end

  test "a failed restore verification keeps the chaptered master and the backup", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root
             )

    assert {:error, :backup_rejected} =
             Storage.restore_master_backup(
               reference,
               fn _path -> {:error, :backup_rejected} end,
               root: storage_root
             )

    assert File.read!(master_file) == "chaptered audio"
    assert storage_root |> Path.join(backup_path) |> File.exists?()
  end

  test "a restore without a backup is missing before anything is renamed", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)

    assert {:error, :backup_missing} =
             Storage.restore_master_backup(reference, fn _path -> :ok end, root: storage_root)

    assert File.read!(master_file) == original_bytes
  end

  test "a failed book sync after the restore rename is the distinct post-replacement outcome", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root
             )

    backup_file = Path.join(storage_root, backup_path)
    Process.put(:sync_count, 0)

    # The third directory sync is the book directory after the rename, so
    # the restore already happened and the backup name is already consumed.
    sync_fun = counting_sync_fun(fail_at: 3)

    assert {:error, :post_replace_sync_failed} =
             Storage.restore_master_backup(
               reference,
               fn _path -> :ok end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(master_file) == original_bytes
    refute File.exists?(backup_file)
  end

  test "resolving the newest backup chooses the exact master stem and reports absence", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    backups = backup_directory(master_file)
    File.mkdir!(backups)
    File.chmod!(backups, 0o700)

    wrong_stem = Path.join(backups, "Other Book.pre-chapters-29990101T000000Z-123456.mp3")
    malformed = Path.join(backups, "The Long Book.pre-chapters-not-a-date.mp3")

    overlapping =
      Path.join(
        backups,
        "The Long Book.pre-chapters-extra.pre-chapters-29990101T000000Z-123456.mp3"
      )

    File.write!(wrong_stem, "wrong")
    File.write!(malformed, "malformed")
    File.write!(overlapping, "overlapping")
    File.chmod!(overlapping, 0o600)

    assert {:error, :backup_missing} =
             Storage.resolve_chapter_backup(reference, root: storage_root)

    correct = Path.join(backups, "The Long Book.pre-chapters-29990101T000000Z-123456.mp3")
    File.write!(correct, "backup")
    File.chmod!(correct, 0o600)

    assert {:ok, ^correct} = Storage.resolve_chapter_backup(reference, root: storage_root)
  end

  # Publishes one real master through the owned storage.
  defp publish(storage_root, root) do
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    publish_fixture_master!(storage_root, fixture, "mp3")
  end

  defp backup_directory(master_file) do
    master_file |> Path.dirname() |> Path.join(".pre-chapters")
  end

  # A counting injected directory sync. The replacement runs synchronously
  # in the test process, so the count lives in the process dictionary.
  # `fail_at` makes the invocation with that number report a sync failure;
  # `effect` runs once on the first invocation.
  defp counting_sync_fun(options \\ []) do
    fail_at = Keyword.get(options, :fail_at)
    effect = Keyword.get(options, :effect)

    fn _path ->
      count = Process.get(:sync_count, 0) + 1
      Process.put(:sync_count, count)

      if count == 1 and effect, do: effect.()

      if count == fail_at do
        {:error, :sync_failed}
      else
        :ok
      end
    end
  end
end
