defmodule SoundShelf.Media.MasterAacPreparationTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [band: 2]
  import ExUnit.CaptureLog
  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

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
    assert prepared.true_peak <= -0.95

    assert [measurement, calibration, encode, verification] = invocations(log)
    assert option(measurement, "-af") =~ "TP=-4.125"
    assert option(calibration, "-af") =~ "measured_I="
    assert option(calibration, "-c:a") == nil
    assert option(encode, "-af") =~ "TP=-4.125"
    assert option(encode, "-c:a") == "aac"
    assert option(verification, "-af") =~ "TP=-2.0"
    assert {:ok, retained_source} = Storage.resolve_source(reference, root: storage_root)
    assert File.read!(retained_source) == source_bytes
  end

  test "calibrates a peak-constrained dynamic AAC normalization into both encoded gates", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.dynamic_undershoot_m4a(root), "book.m4a")

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "Dynamic Undershoot", author: "Fixture"},
               root: storage_root
             )

    assert_in_delta prepared.source_loudness, -34.5, 1.0
    assert prepared.normalization_type == :dynamic
    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -0.95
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
    assert prepared.true_peak <= -0.95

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
    # ebur128 reports only one decimal place
    assert true_peak <= -0.9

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
    assert prepared.true_peak <= -0.95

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
    # ebur128 reports only one decimal place
    assert true_peak <= -0.9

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
    assert prepared.true_peak <= -0.95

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
end
