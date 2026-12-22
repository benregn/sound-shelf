defmodule SoundShelf.MasterHelpers do
  @moduledoc """
  The shared checks and FFmpeg wrappers of the master tests.

  Both master test modules stage real fixtures, record the FFmpeg
  invocations and compare the decoded media, so they import these helpers.
  """

  import ExUnit.Assertions
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias SoundShelf.Audio
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt

  # Publishes the prepared candidate as the book's master and removes the
  # candidate link, so the book holds only the source and the master.
  def publish_master!(storage_root, reference, title, prepared) do
    publish_reference = %CandidateAttempt{
      source: reference,
      attempt_directory: Path.dirname(prepared.candidate_reference),
      candidate_reference: prepared.candidate_reference
    }

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(publish_reference, title, root: storage_root)

    attempt = %CandidateAttempt{
      source: reference,
      attempt_directory: Path.dirname(prepared.candidate_reference),
      candidate_reference: prepared.candidate_reference
    }

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    master_path
  end

  def assert_only_source(book_path, reference) do
    source_directory = reference.source_path |> Path.dirname() |> Path.basename()

    assert book_path |> File.ls!() |> Enum.sort() == [
             ".sound-shelf-owner",
             source_directory
           ]
  end

  def stage!(storage_root, source, filename, title \\ "The Long Book") do
    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: source, filename: filename},
               %{author: "A. Writer", title: title},
               root: storage_root,
               max_upload_bytes: 10_000_000
             )

    reference
  end

  # Publishes a fixture file directly as the book's master through the real
  # owned storage, bypassing the media preparation, and returns the typed
  # master reference with the absolute master path. Storage-level tests use
  # it when the candidate's bytes matter less than the publication itself.
  def publish_fixture_master!(storage_root, fixture, extension, title \\ "The Long Book") do
    reference = stage!(storage_root, fixture, "book.#{extension}", title)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(fixture))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    master_reference = %Storage.Master{
      audiobook_id: reference.audiobook_id,
      storage_directory: reference.storage_directory,
      master_path: master_path
    }

    {master_reference, Path.join(storage_root, master_path)}
  end

  # A test-owned wrapper that records every argument array FFmpeg receives.
  def capture_executable(root, log), do: capture_tool(root, log, "ffmpeg")

  # A test-owned wrapper that records every argument array the tool receives.
  def capture_tool(root, log, tool) do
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

  # A test-owned wrapper that records every invocation, knows the stage it
  # runs and copies the encoded candidate aside before a control changes it.
  # The candidate controls act at the verification stage, so the real encode
  # has already produced the candidate they change.
  def candidate_wrapper(root, log, snippet, extension \\ "mp3") do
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

  # Replace the encoded candidate with another real recording.
  def replace_candidate(path) do
    """
    cp '#{path}' "$input"
    """
  end

  # A test-owned wrapper that records every argument array FFmpeg receives
  # and applies a control snippet to the cover-remux temporary after the
  # real remux produced it, so a test can corrupt exactly what the
  # preservation verification reads. The cover remux is the one invocation
  # that maps the supplied picture input `1:v:0`; its output is the last
  # argument.
  def cover_remux_wrapper(root, log, snippet) do
    path = Path.join(root, "cover-remux-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    File.write!(path, """
    #!/bin/sh
    {
      printf 'invocation\\n'
      for arg in "$@"; do printf '%s\\n' "$arg"; done
    } >> '#{log}'
    remux=no
    for arg in "$@"; do
      if [ "$arg" = '1:v:0' ]; then remux=yes; fi
    done
    if [ "$remux" = "yes" ]; then
      output=""
      for arg in "$@"; do output="$arg"; done
      '#{ffmpeg}' "$@"
      status=$?
      if [ "$status" -eq 0 ]; then
        #{snippet}
      fi
      exit $status
    fi
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A control that drops every metadata tag of the remuxed temporary and
  # keeps its audio, its picture and its chapters.
  def drop_remuxed_tags_control do
    """
    case "$output" in
      *.m4a) demuxer=mov; muxer=ipod ;;
      *) demuxer=mp3; muxer=mp3 ;;
    esac
    stripped="$output.stripped"
    '#{System.find_executable("ffmpeg")}' -nostdin -v error -y -copyts -protocol_whitelist file -f "$demuxer" -i "$output" -map 0:a:0 -map 0:v:0 -c copy -map_metadata -1 -map_chapters 0 -disposition:v:0 attached_pic -f "$muxer" "$stripped"
    mv "$stripped" "$output"
    """
  end

  # A control that overwrites a slice of the remuxed temporary's middle with
  # zeroes. The container stays probeable — the corruption lands inside the
  # compressed audio, away from the headers and the trailer the demuxers
  # read — but the copied stream no longer hashes to its input.
  def corrupt_remuxed_audio_control do
    """
    size=$(wc -c < "$output" | tr -d ' ')
    offset=$((size / 2))
    dd if=/dev/zero of="$output" bs=1024 count=4 seek=$((offset / 1024)) conv=notrunc 2>/dev/null
    """
  end

  # A control that drops every chapter of the remuxed temporary and keeps
  # its audio, its picture and its tags.
  def drop_remuxed_chapters_control do
    """
    case "$output" in
      *.m4a) demuxer=mov; muxer=ipod ;;
      *) demuxer=mp3; muxer=mp3 ;;
    esac
    stripped="$output.stripped"
    '#{System.find_executable("ffmpeg")}' -nostdin -v error -y -copyts -protocol_whitelist file -f "$demuxer" -i "$output" -map 0:a:0 -map 0:v:0 -c copy -map_metadata 0 -map_chapters -1 -disposition:v:0 attached_pic -f "$muxer" "$stripped"
    mv "$stripped" "$output"
    """
  end

  def invocations(log) do
    log
    |> File.read!()
    |> String.split("invocation\n", trim: true)
    |> Enum.map(&String.split(&1, "\n", trim: true))
  end

  # The pipeline stages the recorded invocations really ran, in order.
  def stages(log), do: log |> invocations() |> Enum.map(&stage/1)

  def stage(arguments) do
    cond do
      "md5" in arguments -> :artwork
      "-xerror" in arguments -> :verification
      Enum.any?(arguments, &(&1 in ["libmp3lame", "-n"])) -> :encode
      true -> :measurement
    end
  end

  # The candidate the real encode produced before a control changed it.
  def assert_real_candidate(path, title, author, demuxer \\ "mp3", rate \\ 44_100, channels \\ 1) do
    facts = probe_facts(path, demuxer)
    codec = if demuxer == "mov", do: "aac", else: "mp3"
    sample_rate = Integer.to_string(rate)

    assert [%{"codec_name" => ^codec, "sample_rate" => ^sample_rate, "channels" => ^channels}] =
             facts["streams"] |> Enum.filter(&Map.has_key?(&1, "sample_rate"))

    assert_in_delta String.to_float(facts["format"]["duration"]), 12.0, 0.1
    assert facts["format"]["tags"]["title"] == title
    assert facts["format"]["tags"]["artist"] == author
  end

  # The same input restrictions the production passes use, applied to the
  # independent probe and decode checks.
  def input_restrictions("mp3"), do: ["-protocol_whitelist", "file", "-f", "mp3"]

  def input_restrictions("mov"),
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

  def assert_decodes(path, demuxer) do
    {output, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error", "-xerror"] ++
          input_restrictions(demuxer) ++ ["-i", path, "-f", "null", "-"],
        stderr_to_stdout: true
      )

    assert output == ""
  end

  # A control that drops the attached picture of the encoded candidate and
  # changes nothing else: the audio, the tags and the chapters are copied.
  # The timestamps are copied as well, so the copied chapters keep their
  # times and only the picture is missing.
  def strip_artwork do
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
  def strip_artwork!(path) do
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
  def replace_artwork(replacement, replaced) do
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
  def replace_artwork!(path, replacement) do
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

  def option(args, name) do
    case Enum.find_index(args, &(&1 == name)) do
      nil -> nil
      index -> Enum.at(args, index + 1)
    end
  end

  def options(args, name) do
    args
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.filter(fn [flag, _value] -> flag == name end)
    |> Enum.map(fn [_flag, value] -> value end)
  end

  def probe_facts(path, demuxer \\ "mp3") do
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

  def format_tags(path, demuxer \\ "mp3") do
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

  def chapters(path, demuxer \\ "mp3") do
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
  def attached_picture(path, demuxer \\ "mp3") do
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
  def audio_digest(path, demuxer) do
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
  def artwork_digest(path, demuxer) do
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

  def loudness_facts(path, demuxer \\ "mp3") do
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

  def last_match(output, regex) do
    regex
    |> Regex.scan(output)
    |> List.last()
  end

  # A test-owned wrapper that measures normally but fails the encode, optionally
  # leaving an unexpected file beside the candidate.
  def failing_executable(root, log, stray?, extension \\ "mp3") do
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
  def hanging_encode_wrapper(root, log) do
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
  def unusable_executable(root) do
    path = Path.join(root, "unusable-ffmpeg")

    File.write!(path, """
    #!/bin/sh
    printf 'not a measurement'
    exit 0
    """)

    File.chmod!(path, 0o700)
    path
  end

  # A test-owned wrapper that substitutes a hostile input for the real source
  # at one stage, so that pass really reads it. When save_input is given, the
  # pass's original input is copied aside before the substitution runs.
  def hostile_input_wrapper(root, log, stage, hostile, save_input \\ nil) do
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
  def corrupt_candidate do
    """
    size=$(wc -c < "$input" | tr -d ' ')
    offset=$((size - 16384))
    if [ "$offset" -lt 0 ]; then offset=0; fi
    dd if=/dev/zero of="$input" bs=1024 count=16 seek=$((offset / 1024)) conv=notrunc 2>/dev/null
    """
  end

  # Disguise the encoded candidate as a playlist that points at a sibling
  # sentinel through a symlink.
  def disguise_candidate(sentinel) do
    """
    printf "ffconcat version 1.0\\nfile 'sentinel'\\n" > "$input"
    ln -s '#{sentinel}' "$(dirname "$input")/sentinel"
    """
  end

  # Replace the verification report with a narrow measurement fault.
  def fake_verification(report) do
    """
    printf 'out_time_us=12000000\\nprogress=end\\n' >&2
    printf '%s' '#{report}'
    exit 0
    """
  end

  # Make the verification pass hang so its deadline has to end it.
  def hang_verification do
    """
    exec sleep 30
    """
  end

  # A FIFO sentinel outside the storage root. Its cleanup is registered before
  # any child process can read it.
  def create_sentinel!(root) do
    outside = Path.join(root, "outside")
    File.mkdir_p!(outside)
    sentinel = Path.join(outside, "sentinel")
    {_output, 0} = System.cmd("mkfifo", [sentinel])
    on_exit(fn -> File.rm(sentinel) end)
    sentinel
  end

  # A playlist that points at the sentinel through a sibling symlink, so the
  # concat demuxer can reach it when the restrictions are absent.
  def create_hostile_playlist!(root, sentinel) do
    hostile = Path.join(root, "hostile.mp3")
    link = Path.join(root, "sentinel")
    File.write!(hostile, "ffconcat version 1.0\nfile 'sentinel'\n")
    File.ln_s!(sentinel, link)
    on_exit(fn -> File.rm(link) end)
    hostile
  end

  # The unrestricted control: the playlist really does reach the sentinel and
  # blocks on it until the deadline ends the run.
  def assert_sentinel_reachable(hostile) do
    assert {:error, :timeout} =
             "ffmpeg"
             |> System.find_executable()
             |> Audio.run(
               ["-v", "error", "-f", "concat", "-i", hostile, "-f", "null", "-"],
               timeout: 500
             )
  end

  # The unrestricted control for a real MOV external reference: with drefs
  # enabled the alias really opens the test-owned FIFO sentinel and blocks on
  # it until the deadline ends the probe.
  def assert_external_reference_reaches(hostile) do
    assert {:error, :timeout} =
             "ffprobe"
             |> System.find_executable()
             |> Audio.run(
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
  def assert_isolated_input(args, demuxer) do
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
  def assert_isolated_probe(args) do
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
  def decoded_samples(path, demuxer, channels) do
    {pcm, 0} =
      System.cmd(
        "ffmpeg",
        ["-nostdin", "-v", "error", "-xerror"] ++
          input_restrictions(demuxer) ++ ["-i", path, "-f", "s16le", "-"]
      )

    div(byte_size(pcm), 2 * channels)
  end

  # A control that drops the chapters of the encoded candidate and changes
  # nothing else: the audio, the tags and the attached picture are copied.
  def strip_chapters do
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
  def strip_chapters!(path) do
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
end
