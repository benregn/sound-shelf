defmodule SoundShelf.Media.MasterTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Media
  alias SoundShelf.Media.Probe
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  import ExUnit.CaptureLog

  @moduletag :tmp_dir

  test "prepares a normalized mono candidate with the entered title and author", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, candidate} =
             Media.prepare_candidate(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert candidate.status == :unverified
    assert candidate.sample_rate == 44_100
    assert candidate.channels == 1
    assert candidate.source_duration == 12.0
    assert candidate.measurement.input_i < -16.0
    assert candidate.measurement.normalization_type == :linear

    assert candidate.candidate_reference =~
             ~r{^#{Regex.escape(reference.storage_directory)}/\.attempt-}

    assert String.ends_with?(candidate.candidate_reference, "/candidate.mp3")
    refute Path.type(candidate.candidate_reference) == :absolute

    path = Path.join(storage_root, candidate.candidate_reference)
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

  test "prepares a normalized stereo candidate and keeps the source layout", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.stereo_mp3(root), "book.mp3")

    assert {:ok, candidate} =
             Media.prepare_candidate(
               reference,
               %{title: "Stereo Book", author: "B. Writer"},
               root: storage_root
             )

    assert candidate.channels == 2
    assert candidate.sample_rate == 44_100

    path = Path.join(storage_root, candidate.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 2}] =
             facts["streams"]

    assert facts["format"]["tags"]["title"] == "Stereo Book"
    assert facts["format"]["tags"]["artist"] == "B. Writer"

    {loudness, true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
    assert true_peak <= -1.0
  end

  test "measures without a lossy intermediate and encodes once with the source rate", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.stereo_mp3(root), "book.mp3")

    assert {:ok, candidate} =
             Media.prepare_candidate(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root,
               executable: capture_executable(root, log)
             )

    assert [measurement, encode] = invocations(log)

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
    assert List.last(encode) == Path.join(storage_root, candidate.candidate_reference)

    assert Enum.count(invocations(log), &Enum.any?(&1, fn arg -> arg == "libmp3lame" end)) == 1
  end

  test "bounds every invocation with a finite deadline and keeps the source", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:error, :timeout} =
             Media.prepare_candidate(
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
             Media.prepare_candidate(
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
                 Media.prepare_candidate(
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
             Media.prepare_candidate(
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
             Media.prepare_candidate(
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
             Media.prepare_candidate(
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
               Media.prepare_candidate(reference, metadata, root: storage_root)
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
               Media.prepare_candidate(reference, metadata, root: storage_root)
    end

    book_path = Path.join(storage_root, reference.storage_directory)
    assert Enum.sort(File.ls!(book_path)) == [".sound-shelf-owner", ".upload.mp3"]
  end

  test "falls back to dynamic normalization when the linear constraints fail", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.varied_mp3(root), "book.mp3")

    assert {:ok, candidate} =
             Media.prepare_candidate(
               reference,
               %{title: "The Long Book", author: "A. Writer"},
               root: storage_root
             )

    assert candidate.measurement.input_lra > 7.0
    assert candidate.measurement.normalization_type == :dynamic

    path = Path.join(storage_root, candidate.candidate_reference)
    facts = probe_facts(path)

    assert [%{"codec_name" => "mp3", "sample_rate" => "44100", "channels" => 1}] =
             facts["streams"]

    {loudness, _true_peak} = loudness_facts(path)
    assert_in_delta loudness, -16.0, 1.0
  end

  defp stage!(storage_root, source, filename) do
    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: source, filename: filename},
               %{author: "A. Writer", title: "The Long Book"},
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
