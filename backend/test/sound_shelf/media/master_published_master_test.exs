defmodule SoundShelf.Media.MasterPublishedMasterTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "verifies a published MP3 and M4A master against the retained source without encoding", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, fixture} <- [
          {"mp3", MediaFixtures.mono_mp3(root)},
          {"m4a", MediaFixtures.mono_m4a(root)}
        ] do
      reference = stage!(storage_root, fixture, "book.#{extension}", title)

      assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

      master_path = publish_master!(storage_root, reference, title, prepared)
      log = Path.join(root, "verify-#{extension}.log")

      assert {:ok, verified} =
               Media.verify_published_master(reference, metadata,
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      assert verified.master_reference ==
               reference.storage_directory <> "/The Long Book." <> extension

      assert verified.sample_rate == 44_100
      assert verified.channels == 1
      assert_in_delta verified.source_duration, 12.0, 0.2
      assert_in_delta verified.duration, 12.0, 0.2
      assert_in_delta verified.loudness, -16.0, 1.0
      assert verified.true_peak <= -0.95

      master = Path.join(storage_root, master_path)
      assert File.regular?(master)

      # The rerun measured the source and decoded the master. It never
      # encoded and never allocated a candidate.
      assert stages(log) == [:measurement, :verification]

      recorded = invocations(log)

      assert Enum.all?(recorded, fn arguments ->
               Enum.all?(arguments, &(&1 not in ["libmp3lame", "-c:a"]))
             end)

      book_path = Path.join(storage_root, reference.storage_directory)

      refute book_path |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".attempt-"))
    end
  end

  test "rejects a corrupt published master and leaves it untouched", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)
    corrupt = "this is not an mp3 at all"
    File.write!(master, corrupt)

    assert {:error, :decode_failed} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert File.read!(master) == corrupt

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)
  end

  test "rejects a shortened published master on the shared duration gate", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)
    shortened = MediaFixtures.shortened_mp3(root, "shortened.mp3", title, "A. Writer")
    File.write!(master, File.read!(shortened))

    assert {:error, :duration_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert File.read!(master) == File.read!(shortened)

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)
  end

  test "rejects a published master that carries other tags", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)
    other = MediaFixtures.normalized_mp3(root, "other.mp3", "Another Book", "B. Writer")
    File.write!(master, File.read!(other))

    assert {:error, :metadata_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert File.read!(master) == File.read!(other)
  end

  test "refuses a missing published master and keeps the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)
    File.rm!(master)

    assert {:error, :master_missing} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)
  end

  test "runs the trusted before-verification callback immediately before the real check", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(reference, %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: capture_executable(root, log),
               before_verification: fn ->
                 File.write!(log, "callback\n", [:append])
                 :ok
               end
             )

    assert prepared.sample_rate == 44_100

    # The measurement and the encode ran first, the callback ran once, and
    # the real verification ran immediately after it.
    assert log
           |> File.read!()
           |> String.split("\n")
           |> Enum.filter(&(&1 in ["invocation", "callback"])) ==
             ["invocation", "invocation", "callback", "invocation"]
  end

  test "cleans the candidate and keeps the input when the before-verification callback fails", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :activity_failed} =
             Media.prepare_source(reference, %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               before_verification: fn -> {:error, :activity_failed} end
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "refuses a before-verification option that is not trusted application code", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :invalid_callback} =
             Media.prepare_source(reference, %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               before_verification: :record_activity
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "a raised before-verification callback crashes the attempt", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    # A raise is a bug in trusted callback code: it surfaces unchanged
    # instead of becoming a routine verification refusal, and the attempt
    # fails the way Oban can retry.
    assert_raise RuntimeError, ~r/activity failed/, fn ->
      Media.prepare_source(reference, %{title: "The Long Book", author: "A. Writer"},
        root: storage_root,
        before_verification: fn -> raise "activity failed" end
      )
    end

    # The source is never touched; the candidate attempt stays behind as
    # owned scratch — nothing adopts or reaps it today.
    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)
  end
end
