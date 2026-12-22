defmodule SoundShelf.Media.MasterTagsArtworkTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "replaces existing artwork with a supplied cover in the single audio encode", %{
    tmp_dir: root
  } do
    cover = MediaFixtures.replacement_jpeg(root)

    for {extension, encoder, demuxer} <- [
          {"mp3", "libmp3lame", "mp3"},
          {"m4a", "aac", "mov"}
        ] do
      storage_root = Path.join(root, "storage-#{extension}")
      log = Path.join(root, "invocations-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}")

      metadata = %{title: "The Long Book", author: "A. Writer"}
      media_opts = [root: storage_root, executable: capture_executable(root, log)]
      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)
      assert {:ok, prepared} = Media.embed_cover(reference, original, cover, media_opts)

      candidate = Path.join(storage_root, prepared.candidate_reference)

      assert %{"codec_name" => "mjpeg", "disposition" => %{"attached_pic" => 1}} =
               attached_picture(candidate, demuxer)

      cover_bytes = File.read!(cover)

      cover_digest =
        cover_bytes
        |> then(&:crypto.hash(:md5, &1))
        |> Base.encode16(case: :lower)

      assert artwork_digest(candidate, demuxer) == cover_digest

      invocation_args = invocations(log)
      encoder_count = Enum.count(invocation_args, &(encoder in &1))
      assert encoder_count == 1
      assert_decodes(candidate, demuxer)
    end
  end

  test "embeds a supplied PNG cover by stream copy and verifies the published master", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    cover = MediaFixtures.replacement_png(root)

    cover_digest =
      cover
      |> File.read!()
      |> then(&:crypto.hash(:md5, &1))
      |> Base.encode16(case: :lower)

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "supplied-png-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}", title)
      media_opts = [root: storage_root, executable: capture_executable(root, log)]

      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)

      candidate = Path.join(storage_root, original.candidate_reference)
      audio_before = audio_digest(candidate, demuxer)

      assert {:ok, prepared} = Media.embed_cover(reference, original, cover, media_opts)
      assert prepared.candidate_reference == original.candidate_reference

      # The remux copied the verified audio packets and replaced only the
      # attached picture.
      assert audio_digest(candidate, demuxer) == audio_before

      picture = attached_picture(candidate, demuxer)
      assert picture["codec_name"] == "png"
      assert picture["disposition"]["attached_pic"] == 1
      assert artwork_digest(candidate, demuxer) == cover_digest

      master_path = publish_master!(storage_root, reference, title, prepared)
      master = Path.join(storage_root, master_path)

      # The rerun verifies the published master against the supplied cover:
      # it measures the source, decodes the master and compares the picture.
      assert {:ok, verified} =
               Media.verify_published_master(
                 reference,
                 metadata,
                 [supplied_cover: cover] ++ media_opts
               )

      assert verified.master_reference ==
               reference.storage_directory <> "/The Long Book." <> extension

      assert verified.artwork_warning == nil
      assert artwork_digest(master, demuxer) == cover_digest
      assert_decodes(master, demuxer)

      # One lossy audio encode ran for the whole prepare, embed, publish and
      # verify flow; the cover remux copied every stream.
      calls = invocations(log)
      assert Enum.count(calls, &("-c:a" in &1)) == 1
      remux = Enum.find(calls, &("1:v:0" in &1))
      assert option(remux, "-c") == "copy"
    end
  end

  test "copies the chapters of a chaptered candidate unchanged through the cover remux", %{
    tmp_dir: root
  } do
    cover = MediaFixtures.replacement_jpeg(root)

    for {extension, encoder, demuxer} <- [
          {"mp3", "libmp3lame", "mp3"},
          {"m4a", "aac", "mov"}
        ] do
      storage_root = Path.join(root, "storage-chapters-#{extension}")
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}")

      metadata = %{title: "The Long Book", author: "A. Writer"}
      media_opts = [root: storage_root]
      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)

      candidate = Path.join(storage_root, original.candidate_reference)
      chapters_before = chapters(candidate, demuxer)
      assert chapters_before != []

      assert {:ok, prepared} = Media.embed_cover(reference, original, cover, media_opts)
      assert prepared.candidate_reference == original.candidate_reference

      # The stream copy kept the candidate's chapters exactly: the same
      # count, order, titles and times within the one-millisecond container
      # timebase the chapter write proved.
      chapters_after = chapters(candidate, demuxer)
      assert length(chapters_after) == length(chapters_before)

      for {copied, original_chapter} <- Enum.zip(chapters_after, chapters_before) do
        assert copied.title == original_chapter.title
        assert_in_delta copied.start, original_chapter.start, 0.001
        assert_in_delta copied.end, original_chapter.end, 0.001
      end
    end
  end

  test "fails the embed verification when the remux corrupts the compressed audio", %{
    tmp_dir: root
  } do
    cover = MediaFixtures.replacement_jpeg(root)

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      storage_root = Path.join(root, "storage-audio-#{extension}")
      log = Path.join(root, "audio-remux-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}")

      metadata = %{title: "The Long Book", author: "A. Writer"}
      media_opts = [root: storage_root]
      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)

      candidate = Path.join(storage_root, original.candidate_reference)
      bytes_before = File.read!(candidate)
      executable = cover_remux_wrapper(root, log, corrupt_remuxed_audio_control())

      # The corrupted remux still probes: its container, its codec and its
      # layout are the candidate's own, and only the compressed audio no
      # longer hashes to the input it was copied from. The streamhash gate
      # is what catches corrupted packets the dropped decode gate once
      # measured, so the corruption is the one proof this test owes.
      assert {:error, :audio_mismatch} =
               Media.embed_cover(reference, original, cover,
                 root: storage_root,
                 executable: executable
               )

      # A failed verification leaves the original candidate byte-identical.
      assert File.read!(candidate) == bytes_before
    end
  end

  test "fails the embed verification when the remux drops a supported tag", %{tmp_dir: root} do
    cover = MediaFixtures.replacement_jpeg(root)

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      storage_root = Path.join(root, "storage-tags-#{extension}")
      log = Path.join(root, "tags-remux-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}")

      metadata = %{title: "The Long Book", author: "A. Writer"}
      media_opts = [root: storage_root]
      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)

      candidate = Path.join(storage_root, original.candidate_reference)
      bytes_before = File.read!(candidate)
      executable = cover_remux_wrapper(root, log, drop_remuxed_tags_control())

      assert {:error, :metadata_mismatch} =
               Media.embed_cover(reference, original, cover,
                 root: storage_root,
                 executable: executable
               )

      # A failed verification leaves the original candidate byte-identical.
      assert File.read!(candidate) == bytes_before
    end
  end

  test "fails the embed verification when the remux drops a chapter", %{tmp_dir: root} do
    cover = MediaFixtures.replacement_jpeg(root)

    for {extension, encoder, demuxer} <- [
          {"mp3", "libmp3lame", "mp3"},
          {"m4a", "aac", "mov"}
        ] do
      storage_root = Path.join(root, "storage-chapters-drop-#{extension}")
      log = Path.join(root, "chapters-remux-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}")

      metadata = %{title: "The Long Book", author: "A. Writer"}
      media_opts = [root: storage_root]
      assert {:ok, original} = Media.prepare_source(reference, metadata, media_opts)

      candidate = Path.join(storage_root, original.candidate_reference)
      bytes_before = File.read!(candidate)
      executable = cover_remux_wrapper(root, log, drop_remuxed_chapters_control())

      assert {:error, :chapter_mismatch} =
               Media.embed_cover(reference, original, cover,
                 root: storage_root,
                 executable: executable
               )

      # A failed verification leaves the original candidate byte-identical.
      assert File.read!(candidate) == bytes_before
      assert chapters(candidate, demuxer) != []
    end
  end

  test "preserves the supported source tags in the candidate and lets the entered title and author win",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "preserved-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      source_bytes = File.read!(source)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      candidate = Path.join(storage_root, prepared.candidate_reference)
      tags = format_tags(candidate, demuxer)

      # The entered title and author win over the source's own tags.
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"

      # Every supported source tag survives, so a concrete source tag is
      # proven to reach the candidate instead of only the entered ones.
      assert tags["album"] == "Series One"
      assert tags["comment"] == "RIFFdataWAVE"
      assert tags["genre"] == "Science Fiction"
      assert tags["date"] == "2024-05-06"
      assert tags["composer"] == "A. Composer"

      # The container, the layout and the normalization still hold.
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

      {loudness, true_peak} = loudness_facts(candidate, demuxer)
      assert_in_delta loudness, -16.0, 1.0
      # ebur128 reports only one decimal place
      assert true_peak <= -0.9

      # One measurement, one encode and one verification. The encode is the
      # only invocation that names an encoder.
      assert stages(log) == [:artwork, :measurement, :encode, :verification, :artwork]

      assert log |> invocations() |> Enum.count(&("-c:a" in &1)) == 1

      # The source is still there, byte for byte.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.regular?(resolved)
      assert File.read!(resolved) == source_bytes
    end
  end

  test "supplied series and source URL win over the source album and comment", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{
                   title: title,
                   author: "A. Writer",
                   series: "Second Series",
                   source_url: "https://example.invalid/book"
                 },
                 root: storage_root
               )

      tags = format_tags(Path.join(storage_root, prepared.candidate_reference), demuxer)

      # The supplied values win over the source's album and comment.
      assert tags["album"] == "Second Series"
      assert tags["comment"] == "https://example.invalid/book"

      # The entered values still win, and the other supported source tags
      # still survive.
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"
      assert tags["genre"] == "Science Fiction"
      assert tags["date"] == "2024-05-06"
      assert tags["composer"] == "A. Composer"

      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.regular?(resolved)
    end
  end

  test "rejects blank, unbounded and unknown supplied metadata", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    for metadata <- [
          %{title: "The Long Book", author: "A. Writer", series: "  "},
          %{title: "The Long Book", author: "A. Writer", source_url: ""},
          %{title: "The Long Book", author: "A. Writer", series: String.duplicate("x", 513)},
          %{title: "The Long Book", author: "A. Writer", source_url: 42},
          %{title: "The Long Book", author: "A. Writer", series: "A Series", genre: "Fantasy"}
        ] do
      assert {:error, :invalid_metadata} =
               Media.prepare_source(reference, metadata, root: storage_root)

      assert {:error, :invalid_metadata} =
               Media.verify_published_master(reference, metadata, root: storage_root)
    end

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "fails the candidate verification when a supported source tag was dropped", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    title = "The Long Book"

    reference =
      stage!(
        storage_root,
        MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true),
        "book.mp3",
        title
      )

    # The replacement carries the entered title and author, but none of the
    # supported source tags.
    stripped = MediaFixtures.normalized_mp3(root, "stripped.mp3", title, "A. Writer")
    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(stripped))

    assert {:error, :metadata_mismatch} =
             Media.prepare_source(reference, %{title: title, author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The real encode produced the candidate and only the verification stage
    # changed it, so the tag comparison is what rejected it.
    assert stages(log) == [:artwork, :measurement, :encode, :verification]
    assert_real_candidate(encoded, title, "A. Writer")
    assert format_tags(encoded)["genre"] == "Science Fiction"

    stripped_tags = format_tags(stripped)
    refute Map.has_key?(stripped_tags, "genre")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "verifies a published master whose supported source tags survived", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "verify-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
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

      tags = format_tags(master, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"
      assert tags["album"] == "Series One"
      assert tags["comment"] == "RIFFdataWAVE"
      assert tags["genre"] == "Science Fiction"
      assert tags["date"] == "2024-05-06"
      assert tags["composer"] == "A. Composer"
    end
  end

  test "fails the shared published-master verification when a supported source tag was dropped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}
    source = MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true)
    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)

    # The published master carried the supported source tags.
    assert format_tags(master)["genre"] == "Science Fiction"

    stripped = MediaFixtures.normalized_mp3(root, "stripped.mp3", title, "A. Writer")
    File.write!(master, File.read!(stripped))

    assert {:error, :metadata_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert File.read!(master) == File.read!(stripped)

    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)
  end

  test "preserves attached JPEG artwork through preparation and published verification", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "artwork-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      source_bytes = File.read!(source)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      candidate = Path.join(storage_root, prepared.candidate_reference)

      # The candidate carries the source's picture with its attached
      # disposition.
      picture = attached_picture(candidate, demuxer)
      assert picture["codec_name"] == "mjpeg"
      assert picture["disposition"]["attached_pic"] == 1

      # The copied picture has the same payload as the source's picture.
      source_digest = artwork_digest(source, demuxer)
      candidate_digest = artwork_digest(candidate, demuxer)
      assert candidate_digest == source_digest

      # The picture is copied inside the same encode, so the audio is still
      # encoded exactly once.
      encode = log |> invocations() |> Enum.find(&("-c:a" in &1))
      assert option(encode, "-c:v") == "copy"
      assert "0:v:0" in options(encode, "-map")
      assert log |> invocations() |> Enum.count(&("-c:a" in &1)) == 1

      # The source is still there, byte for byte.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.read!(resolved) == source_bytes

      verify_log = Path.join(root, "verify-artwork-#{extension}.log")
      master_path = publish_master!(storage_root, reference, title, prepared)

      assert {:ok, verified} =
               Media.verify_published_master(reference, %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: capture_executable(root, verify_log)
               )

      assert verified.master_reference == reference.storage_directory <> "/#{title}.#{extension}"
      assert stages(verify_log) == [:artwork, :measurement, :verification, :artwork]
      refute verify_log |> invocations() |> Enum.any?(&("-c:a" in &1))

      master = Path.join(storage_root, master_path)

      assert %{"codec_name" => "mjpeg", "disposition" => %{"attached_pic" => 1}} =
               attached_picture(master, demuxer)

      assert artwork_digest(master, demuxer) == source_digest
    end
  end

  test "preserves the supported attached PNG picture in the candidate", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "artwork-png-#{extension}.log")

      source =
        MediaFixtures.decorated(root, extension, codec,
          measurable: true,
          image: :png,
          duration: 4
        )

      source_bytes = File.read!(source)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: capture_executable(root, log)
               )

      candidate = Path.join(storage_root, prepared.candidate_reference)

      # The candidate carries the source's PNG picture with its attached
      # disposition, and the result carries no artwork warning.
      picture = attached_picture(candidate, demuxer)
      assert picture["codec_name"] == "png"
      assert picture["disposition"]["attached_pic"] == 1
      assert prepared.artwork_warning == nil

      # The copied picture has the same payload as the source's picture.
      source_digest = artwork_digest(source, demuxer)
      candidate_digest = artwork_digest(candidate, demuxer)
      assert candidate_digest == source_digest

      # The picture is copied inside the same encode, so the audio is still
      # encoded exactly once.
      encode = log |> invocations() |> Enum.find(&("-c:a" in &1))
      assert option(encode, "-c:v") == "copy"
      assert "0:v:0" in options(encode, "-map")
      assert option(encode, "-disposition:v:0") == "attached_pic"
      assert log |> invocations() |> Enum.count(&("-c:a" in &1)) == 1

      # The audio is still verified and usable.
      assert_in_delta prepared.loudness, -16.0, 1.0
      assert prepared.true_peak <= -0.95

      # The source is still there, byte for byte.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.read!(resolved) == source_bytes
    end
  end

  test "fails the candidate verification when the supported attached picture was dropped", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    title = "The Long Book"

    reference =
      stage!(
        storage_root,
        MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, duration: 4),
        "book.mp3",
        title
      )

    # The control drops the attached picture of the encoded candidate right
    # before the verification reads it and changes nothing else.
    {executable, encoded} = candidate_wrapper(root, log, strip_artwork())

    assert {:error, :artwork_mismatch} =
             Media.prepare_source(reference, %{title: title, author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The picture is gone, so the verification stopped at the artwork check
    # and never measured the payload of a picture that is not there.
    assert stages(log) == [:artwork, :measurement, :encode, :verification]

    # The real encode had preserved the picture, so the artwork comparison is
    # what rejected the candidate.
    assert attached_picture(encoded)["codec_name"] == "mjpeg"

    # The source is still there and the failed candidate is gone.
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "fails the candidate verification when the supported attached PNG picture was dropped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    title = "The Long Book"

    reference =
      stage!(
        storage_root,
        MediaFixtures.decorated(root, "mp3", "libmp3lame",
          measurable: true,
          image: :png,
          duration: 4
        ),
        "book.mp3",
        title
      )

    # The control drops the attached picture of the encoded candidate right
    # before the verification reads it and changes nothing else.
    {executable, encoded} = candidate_wrapper(root, log, strip_artwork())

    assert {:error, :artwork_mismatch} =
             Media.prepare_source(reference, %{title: title, author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The picture is gone, so the verification stopped at the artwork check
    # and never measured the payload of a picture that is not there.
    assert stages(log) == [:artwork, :measurement, :encode, :verification]

    # The real encode had preserved the PNG picture, so the artwork
    # comparison is what rejected the candidate.
    assert attached_picture(encoded)["codec_name"] == "png"

    # The source is still there and the failed candidate is gone.
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "verifies a published master whose supported attached PNG picture survived", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "verify-artwork-png-#{extension}.log")

      source =
        MediaFixtures.decorated(root, extension, codec,
          measurable: true,
          image: :png,
          duration: 4
        )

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

      assert verified.artwork_warning == nil

      # The rerun measured the source, decoded the master and compared the
      # picture. It never encoded and never allocated a candidate.
      assert stages(log) == [:artwork, :measurement, :verification, :artwork]
      refute log |> invocations() |> Enum.any?(&("-c:a" in &1))

      # The master still carries the source's PNG picture with the same
      # payload.
      picture = attached_picture(master, demuxer)
      assert picture["codec_name"] == "png"
      assert picture["disposition"]["attached_pic"] == 1
      assert artwork_digest(master, demuxer) == artwork_digest(source, demuxer)
    end
  end

  test "fails the shared published-master verification when the supported attached picture was dropped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    source = MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, duration: 4)
    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)

    picture = attached_picture(master)
    assert picture["codec_name"] == "mjpeg"

    # The master loses its picture, but keeps its audio, its tags and its
    # chapters.
    strip_artwork!(master)
    stripped_bytes = File.read!(master)

    assert {:error, :artwork_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    # The verification changed nothing and the source is still there.
    assert File.read!(master) == stripped_bytes
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)
  end

  test "fails the shared published-master verification when the supported attached PNG picture was dropped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    source =
      MediaFixtures.decorated(root, "mp3", "libmp3lame",
        measurable: true,
        image: :png,
        duration: 4
      )

    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)

    picture = attached_picture(master)
    assert picture["codec_name"] == "png"

    # The master loses its PNG picture, but keeps its audio, its tags and its
    # chapters.
    strip_artwork!(master)
    stripped_bytes = File.read!(master)

    assert {:error, :artwork_mismatch} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    # The verification changed nothing and the source is still there.
    assert File.read!(master) == stripped_bytes
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)
  end

  test "fails the candidate verification when the supported attached picture was replaced", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "replaced-#{extension}.log")
      replacement = MediaFixtures.replacement_jpeg(root, "replacement-#{extension}.jpg")
      replaced = Path.join(root, "replaced-candidate.#{extension}")

      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      source_bytes = File.read!(source)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      # The control replaces the picture with a different picture of the same
      # codec and changes nothing else.
      {executable, encoded} =
        candidate_wrapper(root, log, replace_artwork(replacement, replaced), extension)

      assert {:error, :artwork_mismatch} =
               Media.prepare_source(reference, %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: executable
               )

      # The picture was there, so the payload was measured and compared.
      assert stages(log) == [:artwork, :measurement, :encode, :verification, :artwork]

      # The replaced candidate still carries a picture of the same codec, but
      # with a different payload.
      picture = attached_picture(replaced, demuxer)
      assert picture["codec_name"] == "mjpeg"
      assert picture["disposition"]["attached_pic"] == 1

      source_digest = artwork_digest(source, demuxer)
      replaced_digest = artwork_digest(replaced, demuxer)
      assert replaced_digest != source_digest

      # Its audio, its tags and its chapters are the ones of the real
      # candidate, so only the picture changed.
      tags = format_tags(replaced, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"
      assert tags["genre"] == "Science Fiction"

      replaced_chapters = replaced |> chapters(demuxer) |> Enum.map(& &1.title)
      encoded_chapters = encoded |> chapters(demuxer) |> Enum.map(& &1.title)
      assert replaced_chapters == encoded_chapters

      # The source is still there, byte for byte, and the failed candidate is
      # gone.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.read!(resolved) == source_bytes

      book_path = Path.join(storage_root, reference.storage_directory)
      assert_only_source(book_path, reference)
    end
  end

  test "fails the candidate verification when the supported attached PNG picture was replaced",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "replaced-png-#{extension}.log")
      replacement = MediaFixtures.replacement_png(root, "replacement-png-#{extension}.png")
      replaced = Path.join(root, "replaced-png-candidate.#{extension}")

      source =
        MediaFixtures.decorated(root, extension, codec,
          measurable: true,
          image: :png,
          duration: 4
        )

      source_bytes = File.read!(source)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      # The control replaces the picture with a different picture of the same
      # codec and changes nothing else.
      {executable, encoded} =
        candidate_wrapper(root, log, replace_artwork(replacement, replaced), extension)

      assert {:error, :artwork_mismatch} =
               Media.prepare_source(reference, %{title: title, author: "A. Writer"},
                 root: storage_root,
                 executable: executable
               )

      # The picture was there, so the payload was measured and compared.
      assert stages(log) == [:artwork, :measurement, :encode, :verification, :artwork]

      # The replaced candidate still carries a PNG picture, but with a
      # different payload.
      picture = attached_picture(replaced, demuxer)
      assert picture["codec_name"] == "png"
      assert picture["disposition"]["attached_pic"] == 1

      source_digest = artwork_digest(source, demuxer)
      replaced_digest = artwork_digest(replaced, demuxer)
      assert replaced_digest != source_digest

      # Its audio, its tags and its chapters are the ones of the real
      # candidate, so only the picture changed.
      tags = format_tags(replaced, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"
      assert tags["genre"] == "Science Fiction"

      replaced_chapters = replaced |> chapters(demuxer) |> Enum.map(& &1.title)
      encoded_chapters = encoded |> chapters(demuxer) |> Enum.map(& &1.title)
      assert replaced_chapters == encoded_chapters

      # The source is still there, byte for byte, and the failed candidate is
      # gone.
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.read!(resolved) == source_bytes

      book_path = Path.join(storage_root, reference.storage_directory)
      assert_only_source(book_path, reference)
    end
  end

  test "fails the shared published-master verification when the supported attached picture was replaced",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      replacement = MediaFixtures.replacement_jpeg(root, "replacement-#{extension}.jpg")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, duration: 4)
      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

      master_path = publish_master!(storage_root, reference, title, prepared)
      master = Path.join(storage_root, master_path)

      # The published master carries the source's picture.
      source_digest = artwork_digest(source, demuxer)
      assert artwork_digest(master, demuxer) == source_digest

      # The master gets a different picture of the same codec and keeps its
      # audio, its tags and its chapters.
      replace_artwork!(master, replacement)
      replaced_bytes = File.read!(master)

      picture = attached_picture(master, demuxer)
      assert picture["codec_name"] == "mjpeg"
      assert picture["disposition"]["attached_pic"] == 1
      assert artwork_digest(master, demuxer) != source_digest

      tags = format_tags(master, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"

      assert {:error, :artwork_mismatch} =
               Media.verify_published_master(reference, metadata, root: storage_root)

      # The verification changed nothing and the source is still there.
      assert File.read!(master) == replaced_bytes
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.regular?(resolved)
    end
  end

  test "fails the shared published-master verification when the supported attached PNG picture was replaced",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      replacement = MediaFixtures.replacement_png(root, "replacement-png-#{extension}.png")

      source =
        MediaFixtures.decorated(root, extension, codec,
          measurable: true,
          image: :png,
          duration: 4
        )

      reference = stage!(storage_root, source, "book.#{extension}", title)

      assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)

      master_path = publish_master!(storage_root, reference, title, prepared)
      master = Path.join(storage_root, master_path)

      # The published master carries the source's PNG picture.
      source_digest = artwork_digest(source, demuxer)
      assert artwork_digest(master, demuxer) == source_digest

      # The master gets a different PNG picture of the same codec and keeps
      # its audio, its tags and its chapters.
      replace_artwork!(master, replacement)
      replaced_bytes = File.read!(master)

      picture = attached_picture(master, demuxer)
      assert picture["codec_name"] == "png"
      assert picture["disposition"]["attached_pic"] == 1
      assert artwork_digest(master, demuxer) != source_digest

      tags = format_tags(master, demuxer)
      assert tags["title"] == title
      assert tags["artist"] == "A. Writer"

      assert {:error, :artwork_mismatch} =
               Media.verify_published_master(reference, metadata, root: storage_root)

      # The verification changed nothing and the source is still there.
      assert File.read!(master) == replaced_bytes
      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.regular?(resolved)
    end
  end

  test "warns about an unsupported attached picture and keeps the verified audio usable", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "unsupported-artwork.log")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    # A GIF attached picture is a genuine unsupported case: only the JPEG and
    # PNG pictures are supported.
    source =
      MediaFixtures.decorated(root, "mp3", "libmp3lame",
        measurable: true,
        image: :gif,
        duration: 4
      )

    reference = stage!(storage_root, source, "book.mp3", title)

    assert {:ok, prepared} =
             Media.prepare_source(reference, metadata,
               root: storage_root,
               executable: capture_executable(root, log)
             )

    candidate = Path.join(storage_root, prepared.candidate_reference)

    # The unsupported picture is not copied, and the result carries a
    # separate warning about it.
    assert attached_picture(candidate) == nil

    assert prepared.artwork_warning ==
             "attached artwork uses an unsupported image codec and was not preserved"

    # The audio is still usable and verified: one encode, the entered values
    # win and the normalization holds.
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -0.95
    assert stages(log) == [:measurement, :encode, :verification]
    assert log |> invocations() |> Enum.count(&("-c:a" in &1)) == 1

    tags = format_tags(candidate)
    assert tags["title"] == title
    assert tags["artist"] == "A. Writer"
    assert tags["genre"] == "Science Fiction"

    # The rerun reports the same warning and the same usable audio.
    master_path = publish_master!(storage_root, reference, title, prepared)
    master = Path.join(storage_root, master_path)

    assert {:ok, verified} =
             Media.verify_published_master(reference, metadata, root: storage_root)

    assert verified.artwork_warning == prepared.artwork_warning
    assert attached_picture(master) == nil

    # The source is still there.
    assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(resolved)
  end
end
