defmodule SoundShelf.Storage.StableViewTest do
  @moduledoc """
  Interface coverage of the stable view: the bracket hands out one private
  hard link of the master under the strict grammar the sweep interprets,
  and exactly that one name is removed again on success, error and raise.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "the view reads the master's exact bytes and the callback result passes through", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    master_bytes = File.read!(master_file)

    result =
      Storage.with_stable_view(
        reference,
        fn view ->
          # The view is a hard link of the master, never a copy: both names
          # share the one inode.
          assert File.lstat!(view).inode == File.lstat!(master_file).inode
          {:ok, File.read!(view)}
        end,
        root: storage_root
      )

    assert {:ok, ^master_bytes} = result
  end

  test "the generated name is the strict grammar the sweep interprets", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    book = Path.dirname(master_file)
    test_pid = self()

    consume = fn view ->
      send(test_pid, {:view_name, Path.basename(view), Path.dirname(view)})
      :ok
    end

    assert :ok = Storage.with_stable_view(reference, consume, root: storage_root)

    assert_received {:view_name, name, ^book}

    assert Regex.match?(
             ~r/^\.stable-view-\d{4}\d{2}\d{2}T\d{2}\d{2}\d{2}Z-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/,
             name
           )
  end

  test "the view is released after a successful consume", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    assert :ok = Storage.with_stable_view(reference, fn _view -> :ok end, root: storage_root)

    refute master_file |> book_entries() |> Enum.any?(&String.starts_with?(&1, ".stable-view-"))
  end

  test "the view is released after an error consume", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    assert {:error, :master_unavailable} =
             Storage.with_stable_view(
               reference,
               fn _view -> {:error, :master_unavailable} end,
               root: storage_root
             )

    refute master_file |> book_entries() |> Enum.any?(&String.starts_with?(&1, ".stable-view-"))
  end

  test "the view is released when the consume raises", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    assert_raise RuntimeError, "consume crashed", fn ->
      Storage.with_stable_view(
        reference,
        fn _view -> raise "consume crashed" end,
        root: storage_root
      )
    end

    refute master_file |> book_entries() |> Enum.any?(&String.starts_with?(&1, ".stable-view-"))
  end

  test "a vanished view at release is not an error", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, _master_file} = publish(storage_root, root)

    consume = fn view ->
      File.rm!(view)
      {:ok, :released_inside}
    end

    assert {:ok, :released_inside} =
             Storage.with_stable_view(reference, consume, root: storage_root)
  end

  test "a fresh view survives the sweep inside the consume", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, _master_file} = publish(storage_root, root)

    consume = fn view ->
      assert {:ok, 0} = Storage.sweep_chapter_backups(root: storage_root)
      assert File.exists?(view)
      :ok
    end

    assert :ok = Storage.with_stable_view(reference, consume, root: storage_root)
  end

  test "the sweep recognizes and removes an aged view the operation generated", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, _master_file} = publish(storage_root, root)

    # The sweep runs as if two days from now. Recognition is the point of
    # the test: the name the operation really generated must be interpreted
    # by the sweep, so its creation time falls past the one-day cutoff and
    # the leftover is removed — a name the sweep does not recognize would
    # survive no matter how old.
    now_fun = fn -> System.system_time(:second) + 2 * 86_400 end

    consume = fn view ->
      assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root, now_fun: now_fun)
      refute File.exists?(view)
      :ok
    end

    assert :ok = Storage.with_stable_view(reference, consume, root: storage_root)
  end

  test "a missing master is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    File.rm!(master_file)

    assert {:error, :master_missing} =
             Storage.with_stable_view(reference, fn _view -> :ok end, root: storage_root)
  end

  test "a foreign book directory is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)
    master_file |> Path.dirname() |> Path.join(".sound-shelf-owner") |> File.rm!()

    assert {:error, :not_owned} =
             Storage.with_stable_view(reference, fn _view -> :ok end, root: storage_root)

    refute master_file |> book_entries() |> Enum.any?(&String.starts_with?(&1, ".stable-view-"))
  end

  test "a symlinked master is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    outside = Path.join(root, "outside.mp3")
    File.write!(outside, "foreign")
    File.rm!(master_file)
    File.ln_s!(outside, master_file)

    assert {:error, :unsafe_file} =
             Storage.with_stable_view(reference, fn _view -> :ok end, root: storage_root)
  end

  test "a failed book sync fails the acquisition and leaves nothing behind", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {reference, master_file} = publish(storage_root, root)

    sync_fun = fn _path -> {:error, :sync_failed} end

    assert {:error, :view_failed} =
             Storage.with_stable_view(
               reference,
               fn _view -> :ok end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    refute master_file |> book_entries() |> Enum.any?(&String.starts_with?(&1, ".stable-view-"))
  end

  test "a malformed reference is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    reference = %Storage.Master{
      audiobook_id: "not-a-uuid",
      storage_directory: "no/such/book",
      master_path: "no/such/book/master.mp3"
    }

    assert {:error, :invalid_reference} =
             Storage.with_stable_view(reference, fn _view -> :ok end, root: storage_root)
  end

  # Publishes one real master through the owned storage.
  defp publish(storage_root, root) do
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    publish_fixture_master!(storage_root, fixture, "mp3")
  end

  defp book_entries(master_file) do
    master_file |> Path.dirname() |> File.ls!()
  end
end
