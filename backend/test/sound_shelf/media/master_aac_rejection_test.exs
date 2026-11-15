defmodule SoundShelf.Media.MasterAacRejectionTest do
  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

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
end
