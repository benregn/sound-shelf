defmodule SoundShelf.Media.MasterTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureLog

  alias SoundShelf.Media
  alias SoundShelf.Media.Runner
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  @moduletag :tmp_dir

  test "prepares and verifies a normalized mono candidate with the entered title and author", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert prepared.sample_rate == 44_100
    assert prepared.channels == 1
    assert prepared.source_duration == 12.0
    assert prepared.duration == 12.0
    assert prepared.source_loudness < -16.0
    assert prepared.normalization_type == :linear

    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    assert prepared.candidate_reference =~
             ~r{^#{Regex.escape(reference.storage_directory)}/\.attempt-}

    assert String.ends_with?(prepared.candidate_reference, "/candidate.mp3")
    refute Path.type(prepared.candidate_reference) == :absolute

    path = Path.join(storage_root, prepared.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 1}] =
             facts["streams"]

    assert facts["format"]["tags"]["title"] == "The Long Book"
    assert facts["format"]["tags"]["artist"] == "A. Writer"

    {loudness, true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
    assert true_peak <= -1.0

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)
  end

  test "prepares producer-independent MP3 and M4A sources through the shared path", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    for {format, extension, fixture} <- [
          {:mp3, "mp3", MediaFixtures.mono_mp3(root)},
          {:m4a, "m4a", MediaFixtures.mono_m4a(root)}
        ] do
      assert {:ok, reservation} =
               Storage.reserve_audiobook(
                 %{author: "A. Writer", title: "Local #{extension}"},
                 root: storage_root
               )

      assert {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
      output = Path.join(attempt.absolute_directory, "source.#{extension}")
      File.cp!(fixture, output)
      source_bytes = File.read!(output)
      assert {:ok, reference} = Storage.finish_source_attempt(attempt, format, root: storage_root)

      assert {:ok, prepared} =
               Media.prepare_source(
                 reference,
                 %{title: "Local #{extension}", author: "A. Writer"},
                 root: storage_root
               )

      assert String.ends_with?(prepared.candidate_reference, "/candidate.#{extension}")
      assert_in_delta prepared.loudness, -16.0, 1.0
      assert prepared.true_peak <= -1.0
      assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
      assert File.read!(source) == source_bytes
    end
  end

  test "prepares and verifies a normalized stereo candidate and keeps the source layout", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.stereo_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "Stereo Book", author: "B. Writer"},
               root: storage_root
             )

    assert prepared.channels == 2
    assert prepared.sample_rate == 44_100
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    path = Path.join(storage_root, prepared.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 2}] =
             facts["streams"]

    assert facts["format"]["tags"]["title"] == "Stereo Book"
    assert facts["format"]["tags"]["artist"] == "B. Writer"

    {loudness, true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
    assert true_peak <= -1.0
  end

  test "returns only the owned relative reference and bounded observations", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    refute prepared.candidate_reference =~ storage_root
    refute prepared.candidate_reference =~ root

    for {_field, value} <- Map.from_struct(prepared) do
      refute is_binary(value) and String.contains?(value, storage_root)
    end

    for observation <- [
          prepared.duration,
          prepared.loudness,
          prepared.true_peak,
          prepared.source_duration,
          prepared.source_loudness
        ] do
      assert is_float(observation)
      assert observation > -1000.0 and observation < 1000.0
    end
  end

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
      source = MediaFixtures.decorated(root, extension, encoder, measurable: true)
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
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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

  test "measures without a lossy intermediate, encodes once and verifies with one real pass", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.stereo_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: capture_executable(root, log)
             )

    assert [measurement, encode, verification] = invocations(log)

    assert option(measurement, "-protocol_whitelist") == "file"
    assert options(measurement, "-f") == ["mp3", "null"]
    assert option(measurement, "-af") =~ "loudnorm="
    assert option(measurement, "-af") =~ "TP=-2.0"
    assert List.last(measurement) == "-"
    refute Enum.any?(measurement, &(&1 == "libmp3lame"))
    refute Enum.any?(measurement, &String.ends_with?(&1, "candidate.mp3"))

    assert option(encode, "-protocol_whitelist") == "file"
    assert options(encode, "-f") == ["mp3", "mp3"]
    assert option(encode, "-c:a") == "libmp3lame"
    assert option(encode, "-q:a") == "2"
    assert option(encode, "-af") =~ "TP=-2.0"
    assert option(encode, "-ar") == "44100"
    assert option(encode, "-ac") == "2"
    assert "-n" in encode
    assert List.last(encode) == Path.join(storage_root, prepared.candidate_reference)

    assert option(verification, "-protocol_whitelist") == "file"
    assert options(verification, "-f") == ["mp3", "null"]
    assert "-xerror" in verification
    assert option(verification, "-i") == Path.join(storage_root, prepared.candidate_reference)
    assert List.last(verification) == "-"

    assert log
           |> invocations()
           |> Enum.count(fn args -> Enum.any?(args, &(&1 == "libmp3lame")) end) ==
             1
  end

  test "bounds every invocation with a finite deadline and keeps the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :timeout} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 1
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "keeps the source and removes the attempt when the encode fails", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: failing_executable(root, log, false)
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "keeps the primary error when the candidate cleanup is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    output =
      capture_log(fn ->
        assert {:error, :command_failed} =
                 Media.prepare_source(
                   reference,
                   %{title: "The Long Book", author: "A. Writer"},
                   root: storage_root,
                   executable: failing_executable(root, log, true)
                 )
      end)

    assert output =~ "candidate_cleanup_failed"
    assert output =~ "reason=unexpected_files"

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)

    assert [attempt] =
             book_path |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".attempt-"))

    assert book_path |> Path.join(attempt) |> File.ls!() == ["stray.txt"]
  end

  test "keeps a generated high-crest AAC master within both encoded loudness gates", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.high_crest_m4a(root), "book.m4a")
    {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    source_bytes = File.read!(source)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "High Crest", author: "Fixture"},
               root: storage_root,
               executable: capture_executable(root, log)
             )

    assert_in_delta prepared.source_loudness, -20.8, 0.5
    assert prepared.normalization_type == :dynamic
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    assert [measurement, encode, verification] = invocations(log)
    assert option(measurement, "-af") =~ "TP=-4.125"
    assert option(encode, "-af") =~ "TP=-4.125"
    assert option(encode, "-c:a") == "aac"
    assert option(verification, "-af") =~ "TP=-2.0"
    assert {:ok, retained_source} = Storage.resolve_source(reference, root: storage_root)
    assert File.read!(retained_source) == source_bytes
  end

  test "prepares and verifies a normalized mono AAC candidate with the entered title and author",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    staged = Path.join(storage_root, reference.source_path)
    staged_bytes = File.read!(staged)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Lóng Book — entrée", author: "A. Wríter & friends"},
               root: storage_root
             )

    assert prepared.sample_rate == 44_100
    assert prepared.channels == 1
    assert prepared.source_loudness < -16.0
    assert prepared.normalization_type == :linear

    assert prepared.source_duration > 11.9 and prepared.source_duration < 12.3
    assert prepared.duration > 0
    assert_in_delta prepared.duration, prepared.source_duration, 0.25
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    assert prepared.candidate_reference =~
             ~r{^#{Regex.escape(reference.storage_directory)}/\.attempt-}

    assert String.ends_with?(prepared.candidate_reference, "/candidate.m4a")
    refute Path.type(prepared.candidate_reference) == :absolute

    path = Path.join(storage_root, prepared.candidate_reference)
    assert band(File.lstat!(path).mode, 0o777) == 0o600
    directory_stat = path |> Path.dirname() |> File.lstat!()
    assert band(directory_stat.mode, 0o777) == 0o700

    facts = probe_facts(path, "mov")

    assert [%{"codec_name" => "aac", "sample_rate" => "44100", "channels" => 1}] =
             facts["streams"]

    assert facts["format"]["tags"]["major_brand"] == "M4A "
    assert facts["format"]["tags"]["title"] == "The Lóng Book — entrée"
    assert facts["format"]["tags"]["artist"] == "A. Wríter & friends"

    assert_decodes(path, "mov")

    {loudness, true_peak} = loudness_facts(path, "mov")
    assert_in_delta loudness, -16.0, 1.0
    assert true_peak <= -1.0

    assert File.read!(staged) == staged_bytes
  end

  test "prepares and verifies a normalized stereo AAC candidate and keeps the source layout",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.stereo_m4a(root), "book.m4a")
    staged = Path.join(storage_root, reference.source_path)
    staged_bytes = File.read!(staged)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "Stereo Book", author: "B. Writer"},
               root: storage_root
             )

    assert prepared.channels == 2
    assert prepared.sample_rate == 48_000
    assert prepared.source_duration > 11.9 and prepared.source_duration < 12.3
    assert prepared.duration > 0
    assert_in_delta prepared.duration, prepared.source_duration, 0.25
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    assert String.ends_with?(prepared.candidate_reference, "/candidate.m4a")

    path = Path.join(storage_root, prepared.candidate_reference)
    assert band(File.lstat!(path).mode, 0o777) == 0o600
    directory_stat = path |> Path.dirname() |> File.lstat!()
    assert band(directory_stat.mode, 0o777) == 0o700

    facts = probe_facts(path, "mov")

    assert [%{"codec_name" => "aac", "sample_rate" => "48000", "channels" => 2}] =
             facts["streams"]

    assert facts["format"]["tags"]["major_brand"] == "M4A "
    assert facts["format"]["tags"]["title"] == "Stereo Book"
    assert facts["format"]["tags"]["artist"] == "B. Writer"

    assert_decodes(path, "mov")

    {loudness, true_peak} = loudness_facts(path, "mov")
    assert_in_delta loudness, -16.0, 1.0
    assert true_peak <= -1.0

    assert File.read!(staged) == staged_bytes
  end

  test "measures, encodes once and verifies an AAC candidate through isolated MOV inputs", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    probe_log = Path.join(root, "probe-invocations.log")
    reference = stage!(storage_root, MediaFixtures.stereo_m4a(root), "book.m4a")
    {:ok, source} = Storage.resolve_source(reference, root: storage_root)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: capture_executable(root, log),
               probe: [executable: capture_tool(root, probe_log, "ffprobe")]
             )

    assert [measurement, encode, verification] = invocations(log)

    assert_isolated_input(measurement, "mov")
    assert options(measurement, "-f") == ["mov", "null"]
    assert option(measurement, "-af") =~ "loudnorm="
    assert List.last(measurement) == "-"
    refute Enum.any?(measurement, &(&1 == "aac"))
    refute Enum.any?(measurement, &String.ends_with?(&1, "candidate.m4a"))

    assert_isolated_input(encode, "mov")
    assert options(encode, "-f") == ["mov", "ipod"]
    assert option(encode, "-c:a") == "aac"
    assert option(encode, "-profile:a") == "aac_low"
    assert option(encode, "-b:a") == "128k"
    assert option(encode, "-ar") == "48000"
    assert option(encode, "-ac") == "2"
    assert "-n" in encode
    assert List.last(encode) == Path.join(storage_root, prepared.candidate_reference)

    assert_isolated_input(verification, "mov")
    assert options(verification, "-f") == ["mov", "null"]
    assert "-xerror" in verification
    assert option(verification, "-i") == Path.join(storage_root, prepared.candidate_reference)
    assert List.last(verification) == "-"

    assert log |> invocations() |> Enum.count(fn args -> Enum.any?(args, &(&1 == "aac")) end) == 1

    # Both FFprobe invocations on the source and both on the candidate keep
    # their restrictions, in order: restricted detection, then forced demuxer.
    candidate = Path.join(storage_root, prepared.candidate_reference)

    assert [source_detect, source_forced, candidate_detect, candidate_forced] =
             invocations(probe_log)

    for args <- [source_detect, source_forced, candidate_detect, candidate_forced] do
      assert_isolated_probe(args)
    end

    assert option(source_detect, "-format_whitelist") == "mov"
    assert option(source_forced, "-f") == "mov"
    assert option(candidate_detect, "-format_whitelist") == "mov"
    assert option(candidate_forced, "-f") == "mov"
    assert option(source_detect, "-i") == source
    assert option(source_forced, "-i") == source
    assert option(candidate_detect, "-i") == candidate
    assert option(candidate_forced, "-i") == candidate
  end

  test "decoded AAC sample accounting stays within the frame allowance on non-frame-aligned input",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    staged = Path.join(storage_root, reference.source_path)
    staged_bytes = File.read!(staged)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    # 12 s at 44,100 Hz is not AAC frame-aligned: 529,200 = 516 x 1,024 + 816.
    # Decoded-sample accounting is independent of the progress reports: the
    # candidate may differ by at most two AAC frames of priming and padding.
    source_samples = decoded_samples(staged, "mov", 1)
    candidate = Path.join(storage_root, prepared.candidate_reference)
    candidate_samples = decoded_samples(candidate, "mov", 1)
    assert abs(candidate_samples - source_samples) <= 2_048

    # The progress-reported durations describe the same decoded audio: on
    # FFmpeg 8.1.1 the loudnorm output timestamps quantize upward to the next
    # 0.1 s, so a report tracks the decoded length within that bound.
    assert_in_delta prepared.source_duration, source_samples / 44_100, 0.1
    assert_in_delta prepared.duration, candidate_samples / 44_100, 0.1

    assert File.read!(staged) == staged_bytes
  end

  test "prepares a low-rate AAC source and keeps its decoded sample accounting",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.low_rate_m4a(root), "book.m4a")
    staged = Path.join(storage_root, reference.source_path)
    staged_bytes = File.read!(staged)

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert prepared.sample_rate == 8_000
    assert prepared.channels == 1
    assert prepared.source_duration > 0
    assert prepared.duration > 0
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    candidate = Path.join(storage_root, prepared.candidate_reference)

    # 12 s at 8,000 Hz is not AAC frame-aligned either: 96,000 = 93 x 1,024 +
    # 768. The two-frame allowance is 256 ms at this rate, and the decoded
    # sample counts still stay within it.
    source_samples = decoded_samples(staged, "mov", 1)
    candidate_samples = decoded_samples(candidate, "mov", 1)
    assert abs(candidate_samples - source_samples) <= 2_048
    assert_in_delta prepared.source_duration, source_samples / 8_000, 0.1
    assert_in_delta prepared.duration, candidate_samples / 8_000, 0.1

    # The rate and layout survive even though the native encoder caps the
    # requested bitrate at this rate.
    facts = probe_facts(candidate, "mov")

    assert [%{"codec_name" => "aac", "sample_rate" => "8000", "channels" => 1}] =
             facts["streams"]

    assert_decodes(candidate, "mov")
    assert File.read!(staged) == staged_bytes
  end

  test "reports unmeasurable AAC audio instead of a fabricated normalization", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.silent_m4a(root), "book.m4a")

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "keeps the AAC source and removes the attempt when the encode fails", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: failing_executable(root, log, false, "m4a")
             )

    # The measurement really ran and only the encode failed.
    assert stages(log) == [:measurement, :encode]

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "a timed-out AAC encode keeps the source and removes the attempt", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    executable = hanging_encode_wrapper(root, log)

    assert {:error, :timeout} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 5_000,
               executable: executable
             )

    # The encode pass really started and was the invocation that timed out.
    assert stages(log) == [:measurement, :encode]
    assert [_measurement, encode] = invocations(log)
    assert "-n" in encode
    assert option(encode, "-c:a") == "aac"

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "keeps the primary error when the AAC candidate cleanup is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    output =
      capture_log(fn ->
        assert {:error, :command_failed} =
                 Media.prepare_source(
                   reference,
                   %{title: "The Long Book", author: "A. Writer"},
                   root: storage_root,
                   executable: failing_executable(root, log, true, "m4a")
                 )
      end)

    assert output =~ "candidate_cleanup_failed"
    assert output =~ "reason=unexpected_files"

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)

    assert [attempt] =
             book_path |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".attempt-"))

    assert book_path |> Path.join(attempt) |> File.ls!() == ["stray.txt"]
  end

  test "rejects a corrupt AAC candidate that does not decode completely", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    {executable, encoded} = candidate_wrapper(root, log, corrupt_candidate(), "m4a")

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The real encode produced the candidate and only the verification stage
    # changed it, so the decode gate is what rejected it.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a shortened but decodable AAC candidate on duration", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    shortened = MediaFixtures.shortened_m4a(root, "shortened.m4a")
    {loudness, _true_peak} = loudness_facts(shortened, "mov")

    # The control decodes and is normalized like a complete candidate, so only
    # its duration can tell it apart from one.
    assert_in_delta loudness, -16.0, 1.0

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(shortened), "m4a")

    assert {:error, :duration_mismatch} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The complete candidate was encoded first, so the duration comparison
    # against the decoded source is what rejected the shorter replacement.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects an AAC candidate that does not carry the entered title and author", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    other =
      MediaFixtures.normalized_m4a(root, "other-tags.m4a", "Another Title", "Another Author")

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(other), "m4a")

    assert {:error, :metadata_mismatch} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects an AAC candidate whose sample rate differs from the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    wrong_rate =
      MediaFixtures.normalized_m4a(root, "wrong-rate.m4a", "The Long Book", "A. Writer", 22_050)

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(wrong_rate), "m4a")

    assert {:error, :invalid_candidate_media} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The replacement decodes and probes as a valid AAC/M4A, so only the
    # source-versus-candidate layout check can tell it apart.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects an AAC candidate whose channel count differs from the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")

    wrong_channels =
      MediaFixtures.normalized_m4a(
        root,
        "wrong-channels.m4a",
        "The Long Book",
        "A. Writer",
        44_100,
        2
      )

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(wrong_channels), "m4a")

    assert {:error, :invalid_candidate_media} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The stereo replacement decodes and probes as a valid AAC/M4A, so only
    # the source-versus-candidate layout check can tell it apart.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "a MOV external-reference source cannot reach the sentinel during the measurement pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    executable = hostile_input_wrapper(root, log, "measurement", hostile)

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really ran with the external-reference input and
    # rejected it fast instead of blocking on the sentinel.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == hostile
    assert_isolated_input(measurement, "mov")

    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a MOV external-reference source cannot reach the sentinel during the encode pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    executable = hostile_input_wrapper(root, log, "encode", hostile)

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement really measured the staged source and only the encode
    # pass received the external-reference input; its empty candidate then
    # failed the verification decode instead of blocking on the sentinel.
    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert [measurement, encode, verification] = invocations(log)
    assert option(measurement, "-i") == staged
    assert_isolated_input(measurement, "mov")
    assert option(encode, "-i") == hostile
    assert_isolated_input(encode, "mov")
    assert "-n" in encode
    assert option(verification, "-i") =~ "candidate.m4a"

    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a MOV external-reference candidate cannot reach the sentinel during verification",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    source = MediaFixtures.mono_m4a(root)
    reference = stage!(storage_root, source, "book.m4a")
    sentinel = create_sentinel!(root)
    hostile = MediaFixtures.external_reference(source, Path.join(root, "alias.m4a"), sentinel)
    encoded = Path.join(root, "encoded-candidate.m4a")
    executable = hostile_input_wrapper(root, log, "verification", hostile, encoded)

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # Measurement and encode really ran on the staged source and produced the
    # real candidate, then only the verification pass read the
    # external-reference input and rejected it fast.
    assert [_measurement, _encode, verification] = invocations(log)
    assert option(verification, "-i") == hostile
    assert_isolated_input(verification, "mov")
    assert "-xerror" in verification
    assert_real_candidate(encoded, "The Long Book", "A. Writer", "mov", 44_100, 1)

    assert {:ok, staged} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(staged)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same external reference really reaches the
    # sentinel when the MOV restrictions are absent.
    assert_external_reference_reaches(hostile)
  end

  test "a disguised playlist cannot contact a test-owned listener during the measurement pass",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_m4a(root), "book.m4a")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)
    playlist = Path.join(root, "playlist.m4a")

    File.write!(
      playlist,
      "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nhttp://127.0.0.1:#{port}/segment.m4s\n#EXT-X-ENDLIST\n"
    )

    executable = hostile_input_wrapper(root, log, "measurement", playlist)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really opened the playlist with the forced MOV
    # demuxer and failed before any protocol could contact the listener.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == playlist
    assert_isolated_input(measurement, "mov")
    assert {:error, :timeout} = :gen_tcp.accept(listener, 50)

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really reaches the listener when
    # the demuxer and protocol restrictions are absent.
    responder =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 2_000)
        :gen_tcp.send(socket, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n")
        :gen_tcp.close(socket)
        :connected
      end)

    assert {:error, :command_failed} =
             "ffprobe"
             |> System.find_executable()
             |> Runner.run(
               [
                 "-v",
                 "error",
                 "-protocol_whitelist",
                 "file,http,tcp",
                 "-f",
                 "hls",
                 "-show_streams",
                 "-i",
                 playlist
               ],
               timeout: 2_000
             )

    assert :connected = Task.await(responder)
  end

  test "reports unmeasurable audio instead of a fabricated normalization", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.silent_mp3(root), "book.mp3")

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects an invalid measurement report without touching the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :invalid_measurement} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: unusable_executable(root)
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects blank, missing and unbounded title and author", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    for metadata <- [
          %{title: "", author: "A. Writer"},
          %{title: "The Long Book", author: "   "},
          %{title: String.duplicate("x", 513), author: "A. Writer"},
          %{author: "A. Writer"},
          %{title: "The Long Book"}
        ] do
      assert {:error, :invalid_metadata} =
               Media.prepare_source(reference, metadata, root: storage_root)
    end
  end

  test "rejects metadata that carries optional keys this increment does not implement", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    for metadata <- [
          %{title: "The Long Book", author: "A. Writer", chapters: [%{title: "One"}]},
          %{title: "The Long Book", author: "A. Writer", artwork: "cover.jpg"}
        ] do
      assert {:error, :invalid_metadata} =
               Media.prepare_source(reference, metadata, root: storage_root)
    end

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "falls back to dynamic normalization when the linear constraints fail", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.varied_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert prepared.normalization_type == :dynamic
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -1.0

    path = Path.join(storage_root, prepared.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 1}] =
             facts["streams"]

    {loudness, _true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
  end

  test "rejects a corrupt candidate that does not decode completely", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    {executable, encoded} = candidate_wrapper(root, log, corrupt_candidate())

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The real encode produced the candidate and only the verification stage
    # changed it, so the decode gate is what rejected it.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a shortened candidate that still decodes", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    shortened = MediaFixtures.shortened_mp3(root, "shortened.mp3")
    {loudness, _true_peak} = loudness_facts(shortened)

    # The control decodes and is normalized like a complete candidate, so only
    # its duration can tell it apart from one.
    assert_in_delta loudness, -16.0, 1.0

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(shortened))

    assert {:error, :duration_mismatch} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    # The complete candidate was encoded first, so the duration comparison
    # against the decoded source is what rejected the shorter replacement.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a silent candidate instead of reporting a verified loudness", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    silent = MediaFixtures.silent_mp3(root, "silent-candidate.mp3")
    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(silent))

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a candidate that does not carry the entered title and author", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    other =
      MediaFixtures.normalized_mp3(root, "other-tags.mp3", "Another Title", "Another Author")

    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(other))

    assert {:error, :metadata_mismatch} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a candidate whose loudness is outside the approved tolerance", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    unnormalized = MediaFixtures.unnormalized_mp3(root, "unnormalized.mp3")
    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(unnormalized))

    assert {:error, :loudness_out_of_range} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a candidate whose encoded true peak is above the approved limit", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    peaky = MediaFixtures.peaky_mp3(root, "peaky.mp3")
    {executable, encoded} = candidate_wrapper(root, log, replace_candidate(peaky))

    assert {:error, :true_peak_too_high} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a malformed verification report", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    {executable, encoded} = candidate_wrapper(root, log, fake_verification("not a measurement"))

    assert {:error, :invalid_measurement} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "rejects a non-finite verification observation", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    {executable, encoded} =
      candidate_wrapper(
        root,
        log,
        fake_verification(~s({"input_i":"-inf","input_tp":"-inf"}))
      )

    assert {:error, :unmeasurable_audio} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "keeps the source, another book and a single encode when verification fails", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    other = stage!(storage_root, MediaFixtures.stereo_mp3(root), "other.mp3", "Another Book")
    {executable, encoded} = candidate_wrapper(root, log, corrupt_candidate())

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: executable
             )

    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    other_path = Path.join(storage_root, other.storage_directory)
    assert_only_source(other_path, other)

    assert log
           |> invocations()
           |> Enum.count(fn args -> Enum.any?(args, &(&1 == "libmp3lame")) end) ==
             1
  end

  test "a verification timeout keeps the source and removes the attempt", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    {executable, _encoded} = candidate_wrapper(root, log, hang_verification())

    assert {:error, :timeout} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 5_000,
               executable: executable
             )

    # The verification pass really ran and was the invocation that timed out.
    assert stages(log) == [:measurement, :encode, :verification]
    assert [_measurement, _encode, verification] = invocations(log)
    assert "-xerror" in verification

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "a disguised playlist candidate cannot read a sibling sentinel", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    {executable, encoded} = candidate_wrapper(root, log, disguise_candidate(sentinel))

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The real candidate was encoded first and only then disguised, so the
    # verification pass really read the disguised candidate and rejected it
    # instead of blocking on the sentinel.
    assert stages(log) == [:measurement, :encode, :verification]
    assert_real_candidate(encoded, "The Long Book", "A. Writer")

    assert [_measurement, _encode, verification] = invocations(log)
    assert "-xerror" in verification
    assert option(verification, "-i") =~ "candidate.mp3"

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(create_hostile_playlist!(root, sentinel))
  end

  test "a hostile source cannot reach a sentinel during the measurement pass", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    hostile = create_hostile_playlist!(root, sentinel)
    executable = hostile_input_wrapper(root, log, "measurement", hostile)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement pass really ran with the hostile input and rejected it
    # fast instead of blocking on the sentinel.
    assert [measurement] = invocations(log)
    assert option(measurement, "-i") == hostile
    assert option(measurement, "-protocol_whitelist") == "file"
    assert options(measurement, "-f") == ["mp3", "null"]

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(hostile)
  end

  test "a hostile source cannot reach a sentinel during the encode pass", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    sentinel = create_sentinel!(root)
    hostile = create_hostile_playlist!(root, sentinel)
    executable = hostile_input_wrapper(root, log, "encode", hostile)
    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)

    assert {:error, :command_failed} =
             Media.prepare_source(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 30_000,
               executable: executable
             )

    # The measurement really measured the staged source and only the encode
    # pass received the hostile input, which it rejected instead of blocking
    # on the sentinel.
    assert [measurement, encode] = invocations(log)
    assert option(measurement, "-i") == source
    assert option(encode, "-i") == hostile
    assert option(encode, "-protocol_whitelist") == "file"
    assert "-n" in encode

    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)

    # Positive control: the same playlist really does reach the sentinel when
    # the demuxer and the protocol restrictions are absent.
    assert_sentinel_reachable(hostile)
  end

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
      assert verified.true_peak <= -1.0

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

    assert {:error, :verification_callback_failed} =
             Media.prepare_source(reference, %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               before_verification: fn -> raise "activity failed" end
             )

    assert {:ok, source} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert_only_source(book_path, reference)
  end

  test "preserves the supported source tags in the candidate and lets the entered title and author win",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "preserved-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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
      assert prepared.true_peak <= -1.0

      {loudness, true_peak} = loudness_facts(candidate, demuxer)
      assert_in_delta loudness, -16.0, 1.0
      assert true_peak <= -1.0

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
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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
      assert prepared.true_peak <= -1.0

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

  test "preserves the supported attached picture in the candidate", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "artwork-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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
    end
  end

  test "preserves the supported attached PNG picture in the candidate", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "artwork-png-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, image: :png)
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
      assert prepared.true_peak <= -1.0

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
        MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true),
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
        MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, image: :png),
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

  test "verifies a published master whose supported attached picture survived", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "verify-artwork-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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

      # The rerun measured the source, decoded the master and compared the
      # picture. It never encoded and never allocated a candidate.
      assert stages(log) == [:artwork, :measurement, :verification, :artwork]
      refute log |> invocations() |> Enum.any?(&("-c:a" in &1))

      # The master still carries the source's picture with the same payload.
      picture = attached_picture(master, demuxer)
      assert picture["codec_name"] == "mjpeg"
      assert picture["disposition"]["attached_pic"] == 1
      assert artwork_digest(master, demuxer) == artwork_digest(source, demuxer)
    end
  end

  test "verifies a published master whose supported attached PNG picture survived", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    title = "The Long Book"
    metadata = %{title: title, author: "A. Writer"}

    for {extension, codec, demuxer} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "mov"}] do
      log = Path.join(root, "verify-artwork-png-#{extension}.log")
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, image: :png)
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

    source = MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true)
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
      MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, image: :png)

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

      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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

      source = MediaFixtures.decorated(root, extension, codec, measurable: true, image: :png)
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
      source = MediaFixtures.decorated(root, extension, codec, measurable: true)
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
      source = MediaFixtures.decorated(root, extension, codec, measurable: true, image: :png)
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
      MediaFixtures.decorated(root, "mp3", "libmp3lame", measurable: true, image: :gif)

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
    assert prepared.true_peak <= -1.0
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

  # Publishes the prepared candidate as the book's master and removes the
  # candidate link, so the book holds only the source and the master.
  defp publish_master!(storage_root, reference, title, prepared) do
    publish_reference = Map.merge(reference, %{candidate_reference: prepared.candidate_reference})

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(publish_reference, title, root: storage_root)

    attempt =
      Map.merge(reference, %{attempt_directory: Path.dirname(prepared.candidate_reference)})

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    master_path
  end

  defp assert_only_source(book_path, reference) do
    source_directory = reference.source_path |> Path.dirname() |> Path.basename()

    assert book_path |> File.ls!() |> Enum.sort() == [
             ".sound-shelf-owner",
             source_directory
           ]
  end

  defp stage!(storage_root, source, filename, title \\ "The Long Book") do
    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: source, filename: filename},
               %{author: "A. Writer", title: title},
               root: storage_root,
               max_upload_bytes: 10_000_000
             )

    reference
  end

  # A test-owned wrapper that records every argument array FFmpeg receives.
  defp capture_executable(root, log), do: capture_tool(root, log, "ffmpeg")

  # A test-owned wrapper that records every argument array the tool receives.
  defp capture_tool(root, log, tool) do
    path = Path.join(root, "capture-#{tool}")
    real = System.find_executable(tool)

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    exec '#{real}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that measures normally but fails the encode, optionally
  # leaving an unexpected file beside the candidate.
  defp failing_executable(root, log, stray?, extension \\ "mp3") do
    path = Path.join(root, "failing-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    stray =
      if stray? do
        """
        for arg in "$@"; do
          case "$arg" in
            */candidate.#{extension}) printf 'stray' > "$(dirname "$arg")/stray.txt" ;;
          esac
        done
        """
      else
        ""
      end

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    for arg in "$@"; do
      if [ "$arg" = "null" ]; then exec '#{ffmpeg}' "$@"; fi
    done
    #{stray}
    exit 3
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that records invocations and hangs only the encode
  # pass, so that pass's own deadline has to end it.
  defp hanging_encode_wrapper(root, log) do
    path = Path.join(root, "hang-encode-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    for arg in "$@"; do
      if [ "$arg" = "-n" ]; then exec sleep 30; fi
    done
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that reports an unreadable measurement.
  defp unusable_executable(root) do
    path = Path.join(root, "unusable-ffmpeg")

    File.write!(path, """
    #!/bin/sh
    printf 'not a measurement'
    exit 0
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that records every invocation, knows the stage it
  # runs and copies the encoded candidate aside before a control changes it.
  # The candidate controls act at the verification stage, so the real encode
  # has already produced the candidate they change.
  defp candidate_wrapper(root, log, snippet, extension \\ "mp3") do
    path = Path.join(root, "candidate-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")
    encoded = Path.join(root, "encoded-candidate.#{extension}")

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    stage=measurement
    input=""
    previous=""
    for arg in "$@"; do
      case "$arg" in
        libmp3lame|-n) stage=encode ;;
        -xerror) stage=verification ;;
      esac
      if [ "$previous" = "-i" ]; then input="$arg"; fi
      previous="$arg"
    done
    if [ "$stage" = "verification" ]; then
      cp "$input" '#{encoded}'
      #{snippet}
      '#{ffmpeg}' "$@"
      status=$?
      # The disguise control leaves a sibling symlink behind. It is test
      # owned, so the wrapper removes it again.
      rm -f "$(dirname "$input")/sentinel"
      exit $status
    fi
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    {path, encoded}
  end

  # A test-owned wrapper that substitutes a hostile input for the real source
  # at one stage, so that pass really reads it. When save_input is given, the
  # pass's original input is copied aside before the substitution runs.
  defp hostile_input_wrapper(root, log, stage, hostile, save_input \\ nil) do
    path = Path.join(root, "hostile-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    File.write!(path, """
    #!/bin/bash
    current=measurement
    for arg in "$@"; do
      case "$arg" in
        libmp3lame|-n) current=encode ;;
        -xerror) current=verification ;;
      esac
    done
    arguments=()
    input=""
    previous=""
    for arg in "$@"; do
      if [ "$previous" = "-i" ]; then input="$arg"; fi
      if [ "$current" = '#{stage}' ] && [ "$previous" = "-i" ]; then arg='#{hostile}'; fi
      arguments+=("$arg")
      previous="$arg"
    done
    if [ -n '#{save_input}' ] && [ "$current" = '#{stage}' ] && [ -n "$input" ]; then
      cp "$input" '#{save_input}'
    fi
    {
      printf 'invocation\\n'
      for arg in "${arguments[@]}"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    exec '#{ffmpeg}' "${arguments[@]}"
    """)

    File.chmod!(path, 0o700)
    path
  end

  # Overwrite the tail of the encoded candidate so it no longer decodes.
  defp corrupt_candidate do
    """
    size=$(wc -c < "$input" | tr -d ' ')
    offset=$((size - 16384))
    if [ "$offset" -lt 0 ]; then offset=0; fi
    dd if=/dev/zero of="$input" bs=1024 count=16 seek=$((offset / 1024)) conv=notrunc 2>/dev/null
    """
  end

  # Replace the encoded candidate with another real recording.
  defp replace_candidate(path) do
    """
    cp '#{path}' "$input"
    """
  end

  # Disguise the encoded candidate as a playlist that points at a sibling
  # sentinel through a symlink.
  defp disguise_candidate(sentinel) do
    """
    printf "ffconcat version 1.0\\nfile 'sentinel'\\n" > "$input"
    ln -s '#{sentinel}' "$(dirname "$input")/sentinel"
    """
  end

  # Replace the verification report with a narrow measurement fault.
  defp fake_verification(report) do
    """
    printf 'out_time_us=12000000\\nprogress=end\\n' >&2
    printf '%s' '#{report}'
    exit 0
    """
  end

  # Make the verification pass hang so its deadline has to end it.
  defp hang_verification do
    """
    exec sleep 30
    """
  end

  defp invocations(log) do
    log
    |> File.read!()
    |> String.split("invocation\n", trim: true)
    |> Enum.map(&String.split(&1, "\n", trim: true))
  end

  # The pipeline stages the recorded invocations really ran, in order.
  defp stages(log), do: log |> invocations() |> Enum.map(&stage/1)

  defp stage(arguments) do
    cond do
      "md5" in arguments -> :artwork
      "-xerror" in arguments -> :verification
      Enum.any?(arguments, &(&1 in ["libmp3lame", "-n"])) -> :encode
      true -> :measurement
    end
  end

  # The candidate the real encode produced before a control changed it.
  defp assert_real_candidate(path, title, author, demuxer \\ "mp3", rate \\ 44_100, channels \\ 1) do
    facts = probe_facts(path, demuxer)
    codec = if demuxer == "mov", do: "aac", else: "mp3"
    sample_rate = Integer.to_string(rate)

    assert [%{"codec_name" => ^codec, "sample_rate" => ^sample_rate, "channels" => ^channels}] =
             facts["streams"] |> Enum.filter(&Map.has_key?(&1, "sample_rate"))

    assert_in_delta String.to_float(facts["format"]["duration"]), 12.0, 0.1
    assert facts["format"]["tags"]["title"] == title
    assert facts["format"]["tags"]["artist"] == author
  end

  # A FIFO sentinel outside the storage root. Its cleanup is registered before
  # any child process can read it.
  defp create_sentinel!(root) do
    outside = Path.join(root, "outside")
    File.mkdir_p!(outside)
    sentinel = Path.join(outside, "sentinel")
    {_output, 0} = System.cmd("mkfifo", [sentinel])
    on_exit(fn -> File.rm(sentinel) end)
    sentinel
  end

  # A playlist that points at the sentinel through a sibling symlink, so the
  # concat demuxer can reach it when the restrictions are absent.
  defp create_hostile_playlist!(root, sentinel) do
    hostile = Path.join(root, "hostile.mp3")
    link = Path.join(root, "sentinel")
    File.write!(hostile, "ffconcat version 1.0\nfile 'sentinel'\n")
    File.ln_s!(sentinel, link)
    on_exit(fn -> File.rm(link) end)
    hostile
  end

  # The unrestricted control: the playlist really does reach the sentinel and
  # blocks on it until the deadline ends the run.
  defp assert_sentinel_reachable(hostile) do
    assert {:error, :timeout} =
             "ffmpeg"
             |> System.find_executable()
             |> Runner.run(
               ["-v", "error", "-f", "concat", "-i", hostile, "-f", "null", "-"],
               timeout: 500
             )
  end

  # The unrestricted control for a real MOV external reference: with drefs
  # enabled the alias really opens the test-owned FIFO sentinel and blocks on
  # it until the deadline ends the probe.
  defp assert_external_reference_reaches(hostile) do
    assert {:error, :timeout} =
             "ffprobe"
             |> System.find_executable()
             |> Runner.run(
               [
                 "-v",
                 "error",
                 "-f",
                 "mov",
                 "-enable_drefs",
                 "1",
                 "-use_absolute_path",
                 "1",
                 "-show_streams",
                 "-i",
                 hostile
               ],
               timeout: 500
             )
  end

  # Every production input pass keeps only local files, forces the one
  # approved demuxer and disables MOV external references before -i.
  defp assert_isolated_input(args, demuxer) do
    input = Enum.find_index(args, &(&1 == "-i"))

    assert option(args, "-protocol_whitelist") == "file"
    assert args |> options("-f") |> List.first() == demuxer

    assert Enum.find_index(args, &(&1 == "-protocol_whitelist")) < input
    assert Enum.find_index(args, &(&1 == "-f")) < input

    if demuxer == "mov" do
      for flag <- ["-enable_drefs", "-use_absolute_path"] do
        assert option(args, flag) == "0"
        assert Enum.find_index(args, &(&1 == flag)) < input
      end
    end
  end

  # Both FFprobe passes must keep their restrictions: file-only protocols,
  # the one approved demuxer (whitelisted on detection, forced afterwards)
  # and disabled MOV external references/absolute aliases, all before -i.
  defp assert_isolated_probe(args) do
    input = Enum.find_index(args, &(&1 == "-i"))
    assert is_integer(input)
    assert option(args, "-protocol_whitelist") == "file"
    assert option(args, "-enable_drefs") == "0"
    assert option(args, "-use_absolute_path") == "0"

    for flag <- ["-protocol_whitelist", "-enable_drefs", "-use_absolute_path"] do
      assert Enum.find_index(args, &(&1 == flag)) < input
    end

    assert option(args, "-format_whitelist") == "mov" or option(args, "-f") == "mov"
  end

  # Independently counts the samples a file really decodes to, using the same
  # input restrictions as the production passes. Returns samples per channel.
  defp decoded_samples(path, demuxer, channels) do
    {pcm, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error", "-xerror"] ++
          input_restrictions(demuxer) ++ ["-i", path, "-f", "s16le", "-"]
      )

    div(byte_size(pcm), 2 * channels)
  end

  # The same input restrictions the production passes use, applied to the
  # independent probe and decode checks.
  defp input_restrictions("mp3"), do: ["-protocol_whitelist", "file", "-f", "mp3"]

  defp input_restrictions("mov"),
    do: [
      "-protocol_whitelist",
      "file",
      "-f",
      "mov",
      "-enable_drefs",
      "0",
      "-use_absolute_path",
      "0"
    ]

  defp assert_decodes(path, demuxer) do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error", "-xerror"] ++
          input_restrictions(demuxer) ++ ["-i", path, "-f", "null", "-"],
        stderr_to_stdout: true
      )

    assert output == ""
  end

  # A control that drops the chapters of the encoded candidate and changes
  # nothing else: the audio, the tags and the attached picture are copied.
  defp strip_chapters do
    """
    case "$input" in
      *.m4a) demuxer=mov; muxer=ipod ;;
      *) demuxer=mp3; muxer=mp3 ;;
    esac
    stripped="$input.stripped"
    '#{System.find_executable("ffmpeg")}' -nostdin -v error -y -protocol_whitelist file -f "$demuxer" -i "$input" -map 0:a:0 -map 0:v:0 -c copy -map_metadata 0 -map_chapters -1 -disposition:v:0 attached_pic -f "$muxer" "$stripped"
    mv "$stripped" "$input"
    """
  end

  # Drops the chapters of a real file and keeps its audio, its tags and its
  # attached picture.
  defp strip_chapters!(path) do
    demuxer = if Path.extname(path) == ".m4a", do: "mov", else: "mp3"
    muxer = if demuxer == "mov", do: "ipod", else: "mp3"
    stripped = path <> ".stripped"
    ffmpeg = System.find_executable("ffmpeg")

    {_output, 0} =
      System.cmd(
        ffmpeg,
        [
          "-nostdin",
          "-v",
          "error",
          "-y",
          "-protocol_whitelist",
          "file",
          "-f",
          demuxer,
          "-i",
          path,
          "-map",
          "0:a:0",
          "-map",
          "0:v:0",
          "-c",
          "copy",
          "-map_metadata",
          "0",
          "-map_chapters",
          "-1",
          "-disposition:v:0",
          "attached_pic",
          "-f",
          muxer,
          stripped
        ],
        stderr_to_stdout: true
      )

    contents = File.read!(stripped)
    File.write!(path, contents)
    File.rm!(stripped)
  end

  # A control that drops the attached picture of the encoded candidate and
  # changes nothing else: the audio, the tags and the chapters are copied.
  # The timestamps are copied as well, so the copied chapters keep their
  # times and only the picture is missing.
  defp strip_artwork do
    """
    case "$input" in
      *.m4a) demuxer=mov; muxer=ipod ;;
      *) demuxer=mp3; muxer=mp3 ;;
    esac
    stripped="$input.stripped"
    '#{System.find_executable("ffmpeg")}' -nostdin -v error -y -copyts -protocol_whitelist file -f "$demuxer" -i "$input" -map 0:a:0 -c copy -map_metadata 0 -map_chapters 0 -f "$muxer" "$stripped"
    mv "$stripped" "$input"
    """
  end

  # Drops the attached picture of a real file and keeps its audio, its tags
  # and its chapters.
  defp strip_artwork!(path) do
    demuxer = if Path.extname(path) == ".m4a", do: "mov", else: "mp3"
    muxer = if demuxer == "mov", do: "ipod", else: "mp3"
    stripped = path <> ".stripped"
    ffmpeg = System.find_executable("ffmpeg")

    {_output, 0} =
      System.cmd(
        ffmpeg,
        [
          "-nostdin",
          "-v",
          "error",
          "-y",
          "-copyts",
          "-protocol_whitelist",
          "file",
          "-f",
          demuxer,
          "-i",
          path,
          "-map",
          "0:a:0",
          "-c",
          "copy",
          "-map_metadata",
          "0",
          "-map_chapters",
          "0",
          "-f",
          muxer,
          stripped
        ],
        stderr_to_stdout: true
      )

    contents = File.read!(stripped)
    File.write!(path, contents)
    File.rm!(stripped)
  end

  # A control that replaces the attached picture of the encoded candidate with
  # a different picture of the same codec and changes nothing else: the
  # audio, the tags and the chapters are copied. The replaced file is copied
  # aside, so the test can inspect what the control did.
  defp replace_artwork(replacement, replaced) do
    """
    case "$input" in
      *.m4a) demuxer=mov; muxer=ipod ;;
      *) demuxer=mp3; muxer=mp3 ;;
    esac
    swapped="$input.swapped"
    '#{System.find_executable("ffmpeg")}' -nostdin -v error -y -copyts -protocol_whitelist file -f "$demuxer" -i "$input" -protocol_whitelist file -f image2 -i '#{replacement}' -map 0:a:0 -map 1:v:0 -c copy -map_metadata 0 -map_chapters 0 -disposition:v:0 attached_pic -f "$muxer" "$swapped"
    mv "$swapped" "$input"
    cp "$input" '#{replaced}'
    """
  end

  # Replaces the attached picture of a real file with a different picture of
  # the same codec and keeps its audio, its tags and its chapters.
  defp replace_artwork!(path, replacement) do
    demuxer = if Path.extname(path) == ".m4a", do: "mov", else: "mp3"
    muxer = if demuxer == "mov", do: "ipod", else: "mp3"
    swapped = path <> ".swapped"
    ffmpeg = System.find_executable("ffmpeg")

    {_output, 0} =
      System.cmd(
        ffmpeg,
        [
          "-nostdin",
          "-v",
          "error",
          "-y",
          "-copyts",
          "-protocol_whitelist",
          "file",
          "-f",
          demuxer,
          "-i",
          path,
          "-protocol_whitelist",
          "file",
          "-f",
          "image2",
          "-i",
          replacement,
          "-map",
          "0:a:0",
          "-map",
          "1:v:0",
          "-c",
          "copy",
          "-map_metadata",
          "0",
          "-map_chapters",
          "0",
          "-disposition:v:0",
          "attached_pic",
          "-f",
          muxer,
          swapped
        ],
        stderr_to_stdout: true
      )

    contents = File.read!(swapped)
    File.write!(path, contents)
    File.rm!(swapped)
  end

  defp option(args, name) do
    case Enum.find_index(args, &(&1 == name)) do
      nil -> nil
      index -> Enum.at(args, index + 1)
    end
  end

  defp options(args, name) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [flag, _value] -> flag == name end)
    |> Enum.map(fn [_flag, value] -> value end)
  end

  defp probe_facts(path, demuxer \\ "mp3") do
    {output, 0} =
      System.cmd(
        "ffprobe",
        ["-v", "error"] ++
          input_restrictions(demuxer) ++
          [
            "-show_entries",
            "format=duration:format_tags=title,artist,major_brand:stream=codec_name,sample_rate,channels",
            "-of",
            "json",
            path
          ],
        stderr_to_stdout: true
      )

    Jason.decode!(output)
  end

  defp format_tags(path, demuxer \\ "mp3") do
    {output, 0} =
      System.cmd(
        "ffprobe",
        ["-v", "error"] ++
          input_restrictions(demuxer) ++
          ["-show_entries", "format_tags", "-of", "json", path],
        stderr_to_stdout: true
      )

    Jason.decode!(output)["format"]["tags"] || %{}
  end

  defp chapters(path, demuxer \\ "mp3") do
    {output, 0} =
      System.cmd(
        "ffprobe",
        ["-v", "error"] ++
          input_restrictions(demuxer) ++
          [
            "-show_entries",
            "chapter=id,start_time,end_time:chapter_tags=title",
            "-of",
            "json",
            path
          ],
        stderr_to_stdout: true
      )

    output
    |> Jason.decode!()
    |> Map.get("chapters", [])
    |> Enum.map(fn chapter ->
      %{
        start: String.to_float(chapter["start_time"]),
        end: String.to_float(chapter["end_time"]),
        title: get_in(chapter, ["tags", "title"])
      }
    end)
  end

  # The attached picture of a real file, with its disposition.
  defp attached_picture(path, demuxer \\ "mp3") do
    {output, 0} =
      System.cmd(
        "ffprobe",
        ["-v", "error"] ++
          input_restrictions(demuxer) ++
          [
            "-show_entries",
            "stream=codec_name,codec_type:stream_disposition=attached_pic",
            "-of",
            "json",
            path
          ],
        stderr_to_stdout: true
      )

    output
    |> Jason.decode!()
    |> Map.get("streams", [])
    |> Enum.find(&(&1["codec_type"] == "video"))
  end

  # The payload of the audio stream, measured the same way the media module
  # measures the picture payload.
  defp audio_digest(path, demuxer) do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error"] ++
          input_restrictions(demuxer) ++
          ["-i", path, "-map", "0:a:0", "-c", "copy", "-f", "md5", "-"],
        stderr_to_stdout: true
      )

    output |> String.trim() |> String.replace_prefix("MD5=", "")
  end

  # The payload of the attached picture, measured the same way the media
  # module measures it.
  defp artwork_digest(path, demuxer) do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error"] ++
          input_restrictions(demuxer) ++
          ["-i", path, "-map", "0:v:0", "-c", "copy", "-f", "md5", "-"],
        stderr_to_stdout: true
      )

    output |> String.trim() |> String.replace_prefix("MD5=", "")
  end

  defp loudness_facts(path, demuxer \\ "mp3") do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "info"] ++
          input_restrictions(demuxer) ++
          ["-i", path, "-af", "ebur128=peak=true", "-f", "null", "-"],
        stderr_to_stdout: true
      )

    [_match, loudness] = last_match(output, ~r/I:\s+(-?[\d.]+) LUFS/)
    [_match, true_peak] = last_match(output, ~r/Peak:\s+(-?[\d.]+) dBFS/)
    {String.to_float(loudness), String.to_float(true_peak)}
  end

  defp last_match(output, regex) do
    regex
    |> Regex.scan(output)
    |> List.last()
  end
end
