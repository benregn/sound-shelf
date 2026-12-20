defmodule SoundShelf.Media.ChapterWriteTest do
  @moduledoc """
  Fixture coverage of the chapter write: the stream-copy remux, the verified
  replacement and the byte-identical backup on real MP3 and AAC/M4A masters.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @supported_tags ~w(title artist album comment date genre composer)

  test "writes chapters into MP3 and AAC/M4A masters, keeping audio, tags, artwork and a byte-identical backup",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer, first_start} <- [
          {"mp3", "libmp3lame", "mp3", 5.123},
          {"m4a", "aac", "mov", 0.0}
        ] do
      fixture = chapterless_fixture(root, extension, codec)

      {master_reference, master_file} =
        publish_fixture_master!(storage_root, fixture, extension, title)

      original_bytes = File.read!(master_file)
      original_audio = audio_digest(master_file, demuxer)
      original_artwork = artwork_digest(master_file, demuxer)
      original_tags = format_tags(master_file, demuxer)
      duration = probe_duration(master_file, demuxer)

      marks = [
        %{start: first_start, title: "Chapter 1"},
        %{start: 13.456, title: "Chapter 2"}
      ]

      assert {:ok, %{backup_path: backup_path}} =
               Media.write_chapters(master_reference, marks, root: storage_root)

      # The master at the same path carries the requested ordered chapter
      # times and labels within the millisecond container timebase. The MP3
      # keeps the late first start; the AAC/M4A write started chapter 1 at
      # zero in the marks already.
      written = chapters(master_file, demuxer)
      assert Enum.map(written, & &1.title) == ["Chapter 1", "Chapter 2"]
      assert_in_delta hd(written).start, first_start, 0.001
      assert_in_delta Enum.at(written, 1).start, 13.456, 0.001
      assert_in_delta hd(written).end, 13.456, 0.001
      assert_in_delta Enum.at(written, 1).end, round(duration * 1000) / 1000, 0.002

      # The compressed audio, the supported tags and the artwork survived.
      assert audio_digest(master_file, demuxer) == original_audio
      assert artwork_digest(master_file, demuxer) == original_artwork
      assert attached_picture(master_file, demuxer)["disposition"]["attached_pic"] == 1

      written_tags = format_tags(master_file, demuxer)

      for tag <- @supported_tags do
        assert written_tags[tag] == original_tags[tag]
      end

      # The backup is the untouched original, byte-identical, inside the
      # book's own unambiguous pre-chapters namespace.
      backup_file = Path.join(storage_root, backup_path)
      book_directory = Path.dirname(master_file)
      assert Path.dirname(backup_file) == Path.join(book_directory, ".pre-chapters")

      assert Path.basename(backup_file) =~
               ~r/^The Long Book\.pre-chapters-\d{8}T\d{6}Z-\d{6}\.#{extension}$/

      assert File.read!(backup_file) == original_bytes
      assert File.read!(master_file) != original_bytes

      # Neither the temporary nor the metadata file is left behind.
      entries = master_file |> Path.dirname() |> File.ls!()
      refute Enum.any?(entries, &String.starts_with?(&1, ".replace-"))
    end
  end

  test "writes chapters into PNG-artwork MP3 and AAC/M4A masters without changing the artwork payload",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer, first_start} <- [
          {"mp3", "libmp3lame", "mp3", 5.123},
          {"m4a", "aac", "mov", 0.0}
        ] do
      fixture = chapterless_fixture(root, extension, codec, "png")

      {master_reference, master_file} =
        publish_fixture_master!(storage_root, fixture, extension, title)

      original_audio = audio_digest(master_file, demuxer)
      original_artwork = artwork_digest(master_file, demuxer)
      assert attached_picture(master_file, demuxer)["codec_name"] == "png"

      marks = [
        %{start: first_start, title: "Chapter 1"},
        %{start: 13.456, title: "Chapter 2"}
      ]

      assert {:ok, %{backup_path: _backup_path}} =
               Media.write_chapters(master_reference, marks, root: storage_root)

      written_titles = master_file |> chapters(demuxer) |> Enum.map(& &1.title)
      assert written_titles == ["Chapter 1", "Chapter 2"]
      assert audio_digest(master_file, demuxer) == original_audio
      assert artwork_digest(master_file, demuxer) == original_artwork

      written_artwork = attached_picture(master_file, demuxer)
      assert written_artwork["codec_name"] == "png"
      assert written_artwork["disposition"]["attached_pic"] == 1
    end
  end

  test "a master without artwork keeps its chapters write artwork-free", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    fixture =
      Path.join(root, "bare-#{System.unique_integer([:positive])}.mp3")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=frequency=440:sample_rate=44100:duration=24",
          "-c:a",
          "libmp3lame",
          "-metadata",
          "title=Tagged tone",
          "-metadata",
          "artist=A. Writer",
          fixture
        ],
        stderr_to_stdout: true
      )

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}, %{start: 13.456, title: "Chapter 2"}],
               root: storage_root
             )

    written = chapters(master_file, "mp3")
    assert Enum.map(written, & &1.title) == ["Chapter 1", "Chapter 2"]
    assert attached_picture(master_file, "mp3") == nil
    assert storage_root |> Path.join(backup_path) |> File.read!() == original_bytes
  end

  test "an AAC/M4A first start after zero is refused before the remux and leaves the original byte-identical",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "m4a", "aac")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "m4a", "The Long Book")

    original_bytes = File.read!(master_file)

    # The muxer writes the first AAC/M4A chapter at zero no matter which
    # start the metadata carries, so the requested late start can never
    # verify. The refusal comes before the remux with its own reason.
    assert {:error, :first_chapter_not_at_zero} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}, %{start: 13.456, title: "Chapter 2"}],
               root: storage_root
             )

    assert File.read!(master_file) == original_bytes
    assert chapters(master_file, "mov") == []
    book_entries = master_file |> Path.dirname() |> File.ls!()
    refute Enum.any?(book_entries, &String.starts_with?(&1, ".replace-"))
    refute Enum.any?(book_entries, &String.contains?(&1, ".pre-chapters-"))
  end

  test "a master that already carries chapters is refused before anything is written", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    marks = [%{start: 5.123, title: "Chapter 1"}, %{start: 13.456, title: "Chapter 2"}]

    assert {:ok, %{backup_path: _backup}} =
             Media.write_chapters(master_reference, marks, root: storage_root)

    chaptered_bytes = File.read!(master_file)

    # The successful write embedded chapters, and the mutating operation
    # never silently replaces embedded chapters — no matter which caller
    # reaches it.
    assert {:error, :chapters_exist} =
             Media.write_chapters(master_reference, marks, root: storage_root)

    assert File.read!(master_file) == chaptered_bytes
  end

  test "a failed remux leaves the original byte-identical and the temporary removed", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    # The control fails every invocation that writes chapter metadata, so
    # the remux never produces a candidate.
    executable = SoundShelf.ChapterRemuxControl.write(root, "fail")

    assert {:error, :command_failed} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}],
               root: storage_root,
               executable: executable
             )

    assert File.read!(master_file) == original_bytes

    book_entries = master_file |> Path.dirname() |> File.ls!()
    refute Enum.any?(book_entries, &String.starts_with?(&1, ".replace-"))
    refute Enum.any?(book_entries, &String.contains?(&1, ".pre-chapters-"))
  end

  test "a chapterless remux product fails the verification and leaves the original byte-identical",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    # The control runs the real remux and then drops the chapters of the
    # product, so the verification reads a candidate without chapters.
    executable = SoundShelf.ChapterRemuxControl.write(root, "strip")

    assert {:error, :chapter_mismatch} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}],
               root: storage_root,
               executable: executable
             )

    assert File.read!(master_file) == original_bytes

    book_entries = master_file |> Path.dirname() |> File.ls!()
    refute Enum.any?(book_entries, &String.starts_with?(&1, ".replace-"))
    refute Enum.any?(book_entries, &String.contains?(&1, ".pre-chapters-"))
  end

  test "invalid chapter marks are refused before anything is written", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)
    duration = probe_duration(master_file, "mp3")

    invalid = [
      [],
      [%{start: -1.0, title: "Chapter 1"}],
      [%{start: 1.0, title: ""}],
      [%{start: 1.0, title: "   "}],
      [%{start: 1.0, title: "line\nbreak"}],
      [%{start: 1.0}],
      [%{title: "Chapter 1"}],
      [%{start: 5.0, title: "Chapter 1"}, %{start: 5.0, title: "Chapter 2"}],
      [%{start: 9.0, title: "Chapter 1"}, %{start: 5.0, title: "Chapter 2"}],
      [%{start: 5.0, title: "Chapter 1"}, %{start: 5.0004, title: "Chapter 2"}],
      [%{start: duration + 1.0, title: "Chapter 1"}],
      [%{start: duration, title: "Chapter 1"}]
    ]

    for marks <- invalid do
      assert {:error, :invalid_chapters} =
               Media.write_chapters(master_reference, marks, root: storage_root)
    end

    assert File.read!(master_file) == original_bytes
  end

  test "a foreign or missing master is refused before anything is written", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    foreign = %{master_reference | audiobook_id: Ash.UUIDv7.generate()}

    assert {:error, :not_owned} =
             Media.write_chapters(foreign, [%{start: 1.0, title: "Chapter 1"}], root: storage_root)

    assert File.read!(master_file) == original_bytes

    File.rm!(master_file)

    assert {:error, :master_missing} =
             Media.write_chapters(
               master_reference,
               [%{start: 1.0, title: "Chapter 1"}],
               root: storage_root
             )
  end

  test "restoring the original consumes the backup and returns the master byte-identical", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    original_bytes = File.read!(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}, %{start: 13.456, title: "Chapter 2"}],
               root: storage_root
             )

    chaptered_bytes = File.read!(master_file)
    backup_file = Path.join(storage_root, backup_path)
    refute chaptered_bytes == original_bytes

    assert {:ok, %{restored_backup_path: ^backup_path}} =
             Media.restore_original_master(master_reference, root: storage_root)

    assert File.read!(master_file) == original_bytes
    assert chapters(master_file, "mp3") == []
    refute File.exists?(backup_file)
  end

  test "restoring an AAC/M4A original returns the master byte-identical", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "m4a", "aac")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "m4a", "The Long Book")

    original_bytes = File.read!(master_file)

    assert {:ok, %{backup_path: backup_path}} =
             Media.write_chapters(
               master_reference,
               [%{start: 0.0, title: "Chapter 1"}, %{start: 13.456, title: "Chapter 2"}],
               root: storage_root
             )

    assert {:ok, %{restored_backup_path: ^backup_path}} =
             Media.restore_original_master(master_reference, root: storage_root)

    assert File.read!(master_file) == original_bytes
    assert chapters(master_file, "mov") == []
  end

  test "a corrupt backup is refused and the chaptered master stays untouched", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    fixture = chapterless_fixture(root, "mp3", "libmp3lame")

    {master_reference, master_file} =
      publish_fixture_master!(storage_root, fixture, "mp3", "The Long Book")

    assert {:ok, %{backup_path: backup_path}} =
             Media.write_chapters(
               master_reference,
               [%{start: 5.123, title: "Chapter 1"}],
               root: storage_root
             )

    chaptered_bytes = File.read!(master_file)
    backup_file = Path.join(storage_root, backup_path)
    File.write!(backup_file, "these bytes are not a media file at all")

    assert {:error, :invalid_candidate_media} =
             Media.restore_original_master(master_reference, root: storage_root)

    assert File.read!(master_file) == chaptered_bytes
    assert File.exists?(backup_file)
  end

  # A chapterless master-quality fixture: real audio, the seven supported
  # tags and one attached picture, generated like the spike fixtures.
  defp chapterless_fixture(root, extension, codec, artwork_extension \\ "jpg") do
    unique = System.unique_integer([:positive])
    cover = Path.join(root, "cover-#{unique}.#{artwork_extension}")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "color=c=blue:s=64x64:d=0.04",
          "-frames:v",
          "1",
          "-update",
          "1",
          cover
        ],
        stderr_to_stdout: true
      )

    path = Path.join(root, "chapterless-#{unique}.#{extension}")

    tags =
      [
        title: "Tagged tone",
        artist: "A. Writer",
        album: "Series One",
        comment: "RIFFdataWAVE",
        date: "2024-05-06",
        genre: "Science Fiction",
        composer: "A. Composer"
      ]

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=frequency=440:sample_rate=44100:duration=24",
          "-i",
          cover,
          "-map",
          "0:a:0",
          "-map",
          "1:v:0",
          "-c:a",
          codec,
          "-c:v",
          "copy",
          "-disposition:v:0",
          "attached_pic"
        ] ++
          Enum.flat_map(tags, fn {key, value} -> ["-metadata", "#{key}=#{value}"] end) ++
          [path],
        stderr_to_stdout: true
      )

    path
  end

  defp probe_duration(path, demuxer) do
    facts = probe_facts(path, demuxer)
    String.to_float(facts["format"]["duration"])
  end
end
