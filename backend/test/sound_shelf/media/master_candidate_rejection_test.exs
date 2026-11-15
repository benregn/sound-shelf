defmodule SoundShelf.Media.MasterCandidateRejectionTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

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
    assert prepared.true_peak <= -0.95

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
end
