defmodule SoundShelf.Media.MasterTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Media
  alias SoundShelf.Media.Probe
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  test "prepares and verifies a normalized mono candidate with the entered title and author", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_mp3(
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

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert File.exists?(source)
  end

  test "prepares and verifies a normalized stereo candidate and keeps the source layout", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.stereo_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_mp3(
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
             Media.prepare_mp3(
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
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: capture_executable(root, log)
             )

    assert [measurement, encode, verification] = invocations(log)

    assert option(measurement, "-protocol_whitelist") == "file"
    assert options(measurement, "-f") == ["mp3", "null"]
    assert option(measurement, "-af") =~ "loudnorm="
    assert List.last(measurement) == "-"
    refute Enum.any?(measurement, &(&1 == "libmp3lame"))
    refute Enum.any?(measurement, &String.ends_with?(&1, "candidate.mp3"))

    assert option(encode, "-protocol_whitelist") == "file"
    assert options(encode, "-f") == ["mp3", "mp3"]
    assert option(encode, "-c:a") == "libmp3lame"
    assert option(encode, "-q:a") == "2"
    assert option(encode, "-ar") == "44100"
    assert option(encode, "-ac") == "2"
    assert "-n" in encode
    assert List.last(encode) == Path.join(storage_root, prepared.candidate_reference)

    assert option(verification, "-protocol_whitelist") == "file"
    assert options(verification, "-f") == ["mp3", "null"]
    assert "-xerror" in verification
    assert option(verification, "-i") == Path.join(storage_root, prepared.candidate_reference)
    assert List.last(verification) == "-"

    assert Enum.count(invocations(log), &Enum.any?(&1, fn arg -> arg == "libmp3lame" end)) == 1
  end

  test "bounds every invocation with a finite deadline and keeps the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :timeout} =
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               timeout: 1
             )

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
  end

  test "keeps the source and removes the attempt when the encode fails", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :command_failed} =
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: failing_executable(root, log, false)
             )

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
  end

  test "keeps the primary error when the candidate cleanup is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    output =
      capture_log(fn ->
        assert {:error, :command_failed} =
                 Media.prepare_mp3(
                   reference,
                   %{title: "The Long Book", author: "A. Writer"},
                   root: storage_root,
                   executable: failing_executable(root, log, true)
                 )
      end)

    assert output =~ "candidate_cleanup_failed"
    assert output =~ "reason=unexpected_files"

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)

    assert [attempt] =
             book_path |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".attempt-"))

    assert File.ls!(Path.join(book_path, attempt)) == ["stray.txt"]
  end

  test "does not prepare AAC sources while AAC staging and probing keep working", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.audio(root, "m4a", "aac"), "book.m4a")

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert {:ok, media} = Probe.probe(source)
    assert media.codec == "aac"

    assert {:error, :unsupported_format} =
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert File.exists?(source)
  end

  test "reports unmeasurable audio instead of a fabricated normalization", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.silent_mp3(root), "book.mp3")

    assert {:error, :unmeasurable_audio} =
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
  end

  test "rejects an invalid measurement report without touching the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :invalid_measurement} =
             Media.prepare_mp3(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: unusable_executable(root)
             )

    assert {:ok, source} = Storage.resolve_upload(reference, root: storage_root)
    assert File.exists?(source)

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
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
               Media.prepare_mp3(reference, metadata, root: storage_root)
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
               Media.prepare_mp3(reference, metadata, root: storage_root)
    end

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
  end

  test "falls back to dynamic normalization when the linear constraints fail", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.varied_mp3(root), "book.mp3")

    assert {:ok, prepared} =
             Media.prepare_mp3(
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
  defp capture_executable(root, log) do
    path = Path.join(root, "capture-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that measures normally but fails the encode, optionally
  # leaving an unexpected file beside the candidate.
  defp failing_executable(root, log, stray?) do
    path = Path.join(root, "failing-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    stray =
      if stray? do
        """
        for arg in "$@"; do
          case "$arg" in
            */candidate.mp3) printf 'stray' > "$(dirname "$arg")/stray.txt" ;;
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

  defp invocations(log) do
    log
    |> File.read!()
    |> String.split("invocation\n", trim: true)
    |> Enum.map(&String.split(&1, "\n", trim: true))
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

  defp probe_facts(path) do
    {output, 0} =
      System.cmd(
        "ffprobe",
        [
          "-v",
          "error",
          "-show_entries",
          "format=duration:format_tags=title,artist:stream=codec_name,sample_rate,channels",
          "-of",
          "json",
          path
        ],
        stderr_to_stdout: true
      )

    Jason.decode!(output)
  end

  defp loudness_facts(path) do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "info", "-i", path, "-af", "ebur128=peak=true", "-f", "null", "-"],
        stderr_to_stdout: true
      )

    [_, loudness] = last_match(output, ~r/I:\s+(-?[\d.]+) LUFS/)
    [_, true_peak] = last_match(output, ~r/Peak:\s+(-?[\d.]+) dBFS/)
    {String.to_float(loudness), String.to_float(true_peak)}
  end

  defp last_match(output, regex) do
    regex
    |> Regex.scan(output)
    |> List.last()
  end
end
