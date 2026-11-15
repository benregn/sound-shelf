defmodule SoundShelf.Media.MasterPreparationTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog
  import SoundShelf.MasterHelpers

  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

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
    assert prepared.true_peak <= -0.95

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
    # ebur128 reports only one decimal place
    assert true_peak <= -0.9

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
      assert prepared.true_peak <= -0.95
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
    assert prepared.true_peak <= -0.95

    path = Path.join(storage_root, prepared.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 2}] =
             facts["streams"]

    assert facts["format"]["tags"]["title"] == "Stereo Book"
    assert facts["format"]["tags"]["artist"] == "B. Writer"

    {loudness, true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
    # ebur128 reports only one decimal place
    assert true_peak <= -0.9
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
end
