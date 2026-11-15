defmodule SoundShelf.Media.MasterChapterTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "preserves the supported source chapters in the candidate and keeps the entered values",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "chapters-#{extension}.log")

      source =
        MediaFixtures.decorated(root, extension, codec, measurable: true, chapters: :multiple)

      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      candidate = Path.join(storage_root, prepared.candidate_reference)
      source_chapters = chapters(source, demuxer)
      candidate_chapters = chapters(candidate, demuxer)

      # Every supported source chapter survives: the same count, the same
      # order, the same titles and the same times within the concrete
      # container tolerance.
      assert length(candidate_chapters) == length(source_chapters)
      assert Enum.map(candidate_chapters, & &1.title) == Enum.map(source_chapters, & &1.title)

      for {expected, actual} <- Enum.zip(source_chapters, candidate_chapters) do
        assert_in_delta actual.start, expected.start, 0.05
        assert_in_delta actual.end, expected.end, 0.05
        assert actual.end >= actual.start
      end

      # The chapters are mapped explicitly instead of being left to the
      # muxer's default copy.
      calls = invocations(log)
      encode = Enum.find(calls, &("-c:a" in &1))
      assert option(encode, "-map_chapters") == "0"

      # The entered title and author still win, the container and the layout
      # stay compatible, and the normalization still holds.
      tags = format_tags(candidate, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"
      assert tags["album"] == "Series One"
      assert tags["comment"] == "RIFFdataWAVE"
      assert tags["genre"] == "Science Fiction"
      assert tags["date"] == "2024-05-06"
      assert tags["composer"] == "A. Composer"

      facts = probe_facts(candidate, demuxer)
      codec_name = if demuxer == "mov", do: "aac", else: "mp3"
      audio = Enum.find(facts["streams"], &Map.has_key?(&1, "sample_rate"))

      assert audio["codec_name"] == codec_name
      assert audio["sample_rate"] == "44100"
      assert audio["channels"] == 1

      assert prepared.sample_rate == 44_100
      assert prepared.channels == 1
      assert_in_delta prepared.loudness, -16.0, 1.0
      assert prepared.true_peak <= -0.95

      # One measurement, one encode and one verification, so the only lossy
      # encode stays at one.
      assert stages(log) == [:artwork, :measurement, :encode, :verification, :artwork]
      assert log |> invocations() |> Enum.count(&("-c:a" in &1)) == 1

      # The source is still there.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.regular?(resolved)
    end
  end

  test "preserves the supported source chapters at a low MP3 sample rate", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    source =
      MediaFixtures.decorated(root, "mp3", "libmp3lame",
        measurable: true,
        chapters: :multiple,
        rate: 8_000
      )

    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} =
             Media.prepare_source(reference, %{title: title, author: "A. Writer"}, root: storage_root)

    candidate = Path.join(storage_root, prepared.candidate_reference)
    source_chapters = chapters(source)
    candidate_chapters = chapters(candidate)

    assert Enum.map(candidate_chapters, & &1.title) == Enum.map(source_chapters, & &1.title)

    # The MP3 encoder delay shifts the chapter times by 1105 samples, so at
    # 8,000 Hz that is about 138 milliseconds and the tolerance has to
    # follow the sample rate.
    for {expected, actual} <- Enum.zip(source_chapters, candidate_chapters) do
      assert_in_delta actual.start, expected.start, 0.15
      assert_in_delta actual.end, expected.end, 0.15
    end

    assert prepared.sample_rate == 8_000
    assert prepared.channels == 1
  end

  test "fails the candidate verification when a supported source chapter was dropped", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    title = "The Long Book"

    reference =
      stage!(
        storage_root,
        MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, chapters: :multiple),
        "book.mp3",
        title
      )

    # The control drops the chapters of the encoded candidate right before
    # the verification reads it and changes nothing else.
    {executable, encoded} = candidate_wrapper(root, log, strip_chapters())

    assert {:error, :chapter_mismatch} =
             Media.prepare_source(reference, %{title: title, author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:artwork, :measurement, :encode, :verification]

    # The real encode had preserved the chapters, so the chapter comparison
    # is what rejected the candidate.
    encoded_chapters = chapters(encoded)
    assert Enum.map(encoded_chapters, & &1.title) == ["Opening", "Middle", "Closing"]

    # The source is still there and the failed candidate is gone.
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "verifies a published master whose supported source chapters survived", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "verify-chapters-#{extension}.log")

      source =
        MediaFixtures.decorated(root, extension, codec, measurable: true, chapters: :multiple)

      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

      master_path = publish_master!(storage_root, reference, title, prepared)
      master = Path.join(storage_root, master_path)

      assert {:ok, verified} =
               Media.verify_published_master(reference, metadata,
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      assert verified.master_reference ==
               reference.storage_directory <> "/The Long Book." <> extension

      # The rerun measured the source and decoded the master. It never
      # encoded and never allocated a candidate.
      assert stages(log) == [:artwork, :measurement, :verification, :artwork]
      refute log |> invocations() |> Enum.any?(&("-c:a" in &1))

      # The master still carries the source's chapters.
      source_chapters = chapters(source, demuxer)
      master_chapters = chapters(master, demuxer)

      assert Enum.map(master_chapters, & &1.title) == Enum.map(source_chapters, & &1.title)

      for {expected, actual} <- Enum.zip(source_chapters, master_chapters) do
        assert_in_delta actual.start, expected.start, 0.05
        assert_in_delta actual.end, expected.end, 0.05
      end
    end
  end

  test "fails the shared published-master verification when a supported source chapter was dropped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    source =
      MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, chapters: :multiple)

    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)

    master_chapters = chapters(master)
    assert Enum.map(master_chapters, & &1.title) == ["Opening", "Middle", "Closing"]

    # The master loses its chapters, but keeps its audio and its tags.
    strip_chapters!(master)
    stripped_bytes = File.read!(master)

    assert {:error, :chapter_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    # The verification changed nothing and the source is still there.
    assert File.read!(master) == stripped_bytes
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)
  end
end
