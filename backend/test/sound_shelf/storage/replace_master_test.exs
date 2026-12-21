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

  test "a callback success without its temporary is the unsafe file it has always been",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    original_bytes = File.read!(master_file)

    # The callback reports success without producing its replacement — a
    # violation of the produce contract. The master replacement reports it
    # as the same unsafe file the validation chain reported before the
    # shared machinery existed; the master is byte-identical.
    assert {:error, :unsafe_file} =
             Storage.replace_master(
               reference,
               fn _temporary -> :ok end,
               root: storage_root
             )

    assert File.read!(master_file) == original_bytes
    # The failure happens before any backup work, so the backup namespace
    # is either absent or empty.
    case master_file |> backup_directory() |> File.ls() do
      {:ok, entries} -> assert entries == []
      {:error, _missing} -> :ok
    end
  end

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
                 assert Path.basename(path) =~
                          ~r/^\.restore-\d{8}T\d{6}Z-\d{6}-\d{8}T\d{6}Z-\d{6}\.mp3$/

                 assert File.stat!(path).inode == File.stat!(backup_file).inode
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

  test "a sweep during restore verification cannot delete the claimed original", %{tmp_dir: root} do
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
    expired_backup = age_backup(backup_file, 31)
    File.rename!(backup_file, expired_backup)
    parent = self()

    restorer =
      spawn(fn ->
        result =
          Storage.restore_master_backup(
            reference,
            fn path ->
              send(parent, :verification_started)

              receive do
                :finish_verification -> :ok
              after
                5_000 -> :ok
              end

              assert File.read!(path) == original_bytes
              :ok
            end,
            root: storage_root
          )

        send(parent, {:restore_result, result})
      end)

    assert_receive :verification_started, 5_000
    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(expired_backup)
    assert [claim] = File.ls!(backups)
    assert claim =~ ~r/^\.restore-\d{8}T\d{6}Z-\d{6}-\d{8}T\d{6}Z-\d{6}\.mp3$/

    send(restorer, :finish_verification)

    assert_receive {:restore_result, result}, 5_000
    assert {:ok, _restored} = result
    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []
  end

  test "a retry never reuses a stale claim as its live protection", %{tmp_dir: root} do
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
    expired_backup = age_backup(backup_file, 31)
    File.rename!(backup_file, expired_backup)

    assert {:error, :probe_interrupted} =
             Storage.restore_master_backup(
               reference,
               fn _path -> {:error, :probe_interrupted} end,
               root: storage_root
             )

    assert [abandoned] =
             backups |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".restore-"))

    abandoned_path = Path.join(backups, abandoned)
    aged_claim = age_claim(abandoned_path, 2)
    File.rename!(abandoned_path, aged_claim)

    assert {:ok, _restored} =
             Storage.restore_master_backup(
               reference,
               fn fresh_claim ->
                 assert File.read!(fresh_claim) == original_bytes
                 refute fresh_claim == aged_claim

                 # The real sweep removes the expired backup and the
                 # abandoned stale claim, while the fresh claim this attempt
                 # is actually using protects the original.
                 assert {:ok, 2} = Storage.sweep_chapter_backups(root: storage_root)
                 assert File.exists?(fresh_claim)
                 :ok
               end,
               root: storage_root
             )

    refute File.exists?(aged_claim)
    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []
  end

  test "a live claim closes the selection-to-link sweep race", %{tmp_dir: root} do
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
    expired_backup = age_backup(backup_file, 31)
    File.rename!(backup_file, expired_backup)

    assert {:ok, %{claim_path: accepted_claim}} =
             Storage.claim_chapter_backup(reference, root: storage_root)

    sweep_between_selection_and_link = fn _source, _claim ->
      if Process.get(:selection_link_swept) do
        :ok
      else
        Process.put(:selection_link_swept, true)
        assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
        :ok
      end
    end

    assert {:ok, %{claim_path: fresh_claim}} =
             Storage.claim_chapter_backup(
               reference,
               root: storage_root,
               before_claim_link: sweep_between_selection_and_link
             )

    refute File.exists?(expired_backup)
    assert File.exists?(accepted_claim)
    assert File.read!(fresh_claim) == original_bytes

    assert backups |> File.ls!() |> Enum.sort() ==
             Enum.sort([Path.basename(accepted_claim), Path.basename(fresh_claim)])
  end

  test "a backup swept between selection and link before acceptance is never claimed", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    backups = backup_directory(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered audio"),
               root: storage_root
             )

    backup_file = Path.join(storage_root, backup_path)
    expired_backup = age_backup(backup_file, 31)
    File.rename!(backup_file, expired_backup)

    sweep_between_selection_and_link = fn _source, _claim ->
      assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
      :ok
    end

    assert {:error, :backup_missing} =
             Storage.claim_chapter_backup(
               reference,
               root: storage_root,
               before_claim_link: sweep_between_selection_and_link
             )

    refute File.exists?(expired_backup)
    assert File.ls!(backups) == []
  end

  test "a retry restores through the claim after the backup is swept, and stale claims sweep clean",
       %{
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
    expired_backup = age_backup(backup_file, 31)
    File.rename!(backup_file, expired_backup)

    interrupted_verify = fn path ->
      assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
      assert File.exists?(path)
      {:error, :probe_interrupted}
    end

    assert {:error, :probe_interrupted} =
             Storage.restore_master_backup(reference, interrupted_verify, root: storage_root)

    refute File.exists?(expired_backup)
    assert [claim] = File.ls!(backups)
    assert backups |> Path.join(claim) |> File.read!() == original_bytes

    # The retry finds the claim even though the backup name is gone, but it
    # does not reuse that older claim as live protection: verification sees a
    # fresh hard link the sweep cannot treat as the abandoned one.
    assert {:ok, _restored} =
             Storage.restore_master_backup(
               reference,
               fn fresh_path ->
                 refute fresh_path == Path.join(backups, claim)
                 :ok
               end,
               root: storage_root
             )

    assert File.read!(master_file) == original_bytes
    assert File.ls!(backups) == []

    # A claim abandoned instead of completed is not a permanent leak: once
    # its own creation is a full day old the same sweep removes it.
    assert {:ok, %{backup_path: second_backup_path}} =
             Storage.replace_master(
               reference,
               &File.write!(&1, "chaptered again"),
               root: storage_root
             )

    assert {:error, :probe_interrupted} =
             Storage.restore_master_backup(
               reference,
               fn _path -> {:error, :probe_interrupted} end,
               root: storage_root
             )

    assert [abandoned] =
             backups |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".restore-"))

    abandoned_path = Path.join(backups, abandoned)
    aged_claim = age_claim(abandoned_path, 2)
    File.rename!(abandoned_path, aged_claim)

    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(aged_claim)
    assert storage_root |> Path.join(second_backup_path) |> File.exists?()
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

  # The same strict backup name with its creation timestamp aged in place.
  defp age_backup(path, days) do
    timestamp =
      DateTime.utc_now()
      |> DateTime.shift(day: -days)
      |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    aged_name =
      path
      |> Path.basename()
      |> String.replace(~r/\.pre-chapters-\d{8}T\d{6}Z/, ".pre-chapters-#{timestamp}")

    path |> Path.dirname() |> Path.join(aged_name)
  end

  # The same strict claim name with its own creation timestamp aged in place.
  defp age_claim(path, days) do
    timestamp =
      DateTime.utc_now()
      |> DateTime.shift(day: -days)
      |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    aged_name =
      path
      |> Path.basename()
      |> String.replace(~r/^\.restore-\d{8}T\d{6}Z/, ".restore-#{timestamp}")

    path |> Path.dirname() |> Path.join(aged_name)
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
