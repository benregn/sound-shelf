defmodule SoundShelf.Media.MasterProgressTest do
  @moduledoc """
  The tapped progress reporting of the media passes.

  The trusted per-call `on_progress` callback wires one
  `-stats_period 5 -progress pipe:2` into every tracked invocation and
  binds the exact pass into the runner tap. These tests exercise the real
  passes through the production argument builders: the argument shapes,
  the pass order, the exemption of the reports from the diagnostic budget
  and the equivalence of the tapped and untapped results.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.Audio
  alias SoundShelf.Media
  alias SoundShelf.Media.FFmpeg
  alias SoundShelf.Media.Verification.SourceContract
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  test "a tapped MP3 preparation reports its passes in order with unchanged observations", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    tap = progress_tap()

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: @title, author: @author},
               root: storage_root,
               executable: capture_executable(root, log),
               on_progress: tap
             )

    assert_in_delta prepared.loudness, -16.0, 1.0
    assert prepared.true_peak <= -0.95
    assert prepared.duration == 12.0
    assert prepared.normalization_type == :linear

    # A linear normalization needs no calibration: the measurement, the
    # encode and the candidate verification report in order.
    assert pass_order() == [:measure_source, :encode, :verify_candidate]

    assert [measurement, encode, verification] = invocations(log)

    # One reporting pipe per tracked invocation, at the live period.
    for args <- [measurement, encode, verification] do
      assert options(args, "-progress") == ["pipe:2"]
      assert options(args, "-stats_period") == ["5"]
    end
  end

  test "an untapped preparation keeps the one-hour period and no encode reporting", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    assert {:ok, _prepared} =
             Media.prepare_source(
               reference,
               %{title: @title, author: @author},
               root: storage_root,
               executable: capture_executable(root, log)
             )

    assert [measurement, encode, verification] = invocations(log)

    # Measurement and strict verification keep their legacy capture: one
    # reporting pipe at the one-hour period. The encode reports nothing.
    assert options(measurement, "-progress") == ["pipe:2"]
    assert options(measurement, "-stats_period") == ["3600"]
    assert options(verification, "-progress") == ["pipe:2"]
    assert options(verification, "-stats_period") == ["3600"]
    assert options(encode, "-progress") == []
    assert options(encode, "-stats_period") == []
  end

  test "a tapped dynamic AAC calibration reports each calibration pass in order", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    log = Path.join(root, "invocations.log")
    reference = stage!(storage_root, MediaFixtures.dynamic_undershoot_m4a(root), "book.m4a")

    tap = progress_tap()

    assert {:ok, prepared} =
             Media.prepare_source(
               reference,
               %{title: "Dynamic Undershoot", author: "Fixture"},
               root: storage_root,
               executable: capture_executable(root, log),
               on_progress: tap
             )

    assert prepared.normalization_type == :dynamic
    assert_in_delta prepared.loudness, -16.0, 1.0

    passes = pass_order()
    assert List.first(passes) == :measure_source
    assert List.last(passes) == :verify_candidate

    calibration = Enum.filter(passes, &match?({:calibrate, n} when n in 1..3, &1))

    assert calibration != []

    assert calibration ==
             Enum.sort_by(calibration, fn {:calibrate, n} -> n end)

    # the calibration passes are numbered from one without a gap
    assert Enum.map(calibration, fn {:calibrate, n} -> n end) ==
             Enum.to_list(1..length(calibration))

    assert Enum.find_index(passes, &(&1 == :encode)) >
             Enum.find_index(passes, &match?({:calibrate, _n}, &1))

    # every calibration invocation carries the reporting pipe exactly once
    for args <- invocations(log) do
      if Enum.any?(args, &String.contains?(&1, "measured_I=")) and
           Enum.all?(args, &(&1 != "-c:a")) do
        assert options(args, "-progress") == ["pipe:2"]
        assert options(args, "-stats_period") == ["5"]
      end
    end
  end

  test "a tapped published-master verification reports its own two purposes", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    metadata = %{title: @title, author: @author}

    assert {:ok, prepared} = Media.prepare_source(reference, metadata, root: storage_root)
    master_path = publish_master!(storage_root, reference, @title, prepared)
    log = Path.join(root, "verify.log")

    tap = progress_tap()

    assert {:ok, verified} =
             Media.verify_published_master(reference, metadata,
               root: storage_root,
               executable: capture_executable(root, log),
               on_progress: tap
             )

    assert verified.master_reference == master_path
    assert_in_delta verified.loudness, -16.0, 1.0

    assert pass_order() == [:measure_verification_source, :verify_published]

    assert [measurement, verification] = invocations(log)
    assert options(measurement, "-stats_period") == ["5"]
    assert options(verification, "-stats_period") == ["5"]
  end

  test "positions of well-formed reports arrive tagged with their pass", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    # A test-owned wrapper writes one well-formed report ahead of the real
    # ffmpeg output of every invocation, so the positions are independent
    # of how fast the short fixture decodes.
    wrapper = reporting_wrapper(root)

    tap = progress_tap()

    assert {:ok, _prepared} =
             Media.prepare_source(
               reference,
               %{title: @title, author: @author},
               root: storage_root,
               executable: wrapper,
               on_progress: tap
             )

    positions = pass_positions()

    assert positions[:measure_source] == 1_000_000
    assert positions[:encode] == 1_000_000
    assert positions[:verify_candidate] == 1_000_000
  end

  test "tapped and untapped calibration produce equivalent measurements at a zero diagnostic limit",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.dynamic_undershoot_m4a(root), "book.m4a")
    metadata = %{title: @title, author: @author}

    assert {:ok, contract, source} =
             SourceContract.build(reference, full_metadata(metadata), root: storage_root)

    untapped =
      FFmpeg.calibrate_measurement(source, contract, contract.measurement,
        root: storage_root,
        diagnostic_limit: 0
      )

    tapped =
      FFmpeg.calibrate_measurement(source, contract, contract.measurement,
        root: storage_root,
        diagnostic_limit: 0,
        on_progress: progress_tap()
      )

    assert {:ok, untapped_measurement} = untapped
    assert {:ok, tapped_measurement} = tapped
    assert tapped_measurement == untapped_measurement

    # the zero budget really was crossed by the exempt reports: without the
    # tap the same invocations fail it as soon as they report
    arguments =
      ["-v", "error", "-stats_period", "5", "-progress", "pipe:2"] ++
        FFmpeg.input_arguments("mov", source) ++ ["-map", "0:a:0", "-f", "null", "-"]

    ffmpeg = System.find_executable("ffmpeg")

    assert {:error, :output_limit} = Audio.run(ffmpeg, arguments, diagnostic_limit: 0)
  end

  test "genuine diagnostics within the limit still fail strict decode verification when tapped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")

    # The wrapper adds one small genuine diagnostic only to the strict
    # decode invocation (the one carrying -xerror). The bytes fit the
    # nonzero diagnostic budget; they still make the strict decode unclean.
    wrapper = Path.join(root, "diagnostic-ffmpeg")
    real = System.find_executable("ffmpeg")

    File.write!(wrapper, """
    #!/bin/sh
    case " $* " in
      *" -xerror "*) printf 'decode diagnostic\\n' >&2 ;;
    esac
    exec '#{real}' "$@"
    """)

    File.chmod!(wrapper, 0o700)

    assert {:error, :decode_failed} =
             Media.prepare_source(
               reference,
               %{title: @title, author: @author},
               root: storage_root,
               executable: wrapper,
               diagnostic_limit: 32,
               on_progress: progress_tap()
             )
  end

  test "tapped and untapped encode produce equivalent verified audio at a zero diagnostic limit",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    reference = stage!(storage_root, MediaFixtures.mono_mp3(root), "book.mp3")
    metadata = %{title: @title, author: @author}

    assert {:ok, contract, source} =
             SourceContract.build(reference, full_metadata(metadata), root: storage_root)

    executable = System.find_executable("ffmpeg")

    outputs =
      for mode <- [:untapped, :tapped] do
        candidate = Path.join(root, "encode-#{mode}.mp3")

        opts =
          [diagnostic_limit: 0] ++ if mode == :tapped, do: [on_progress: progress_tap()], else: []

        arguments =
          FFmpeg.encode_arguments(
            source,
            contract,
            contract.measurement,
            candidate,
            contract.expected_tags,
            contract.expected_artwork,
            opts
          )

        runner =
          if mode == :tapped do
            FFmpeg.tracked_runner_options(opts, :encode)
          else
            FFmpeg.runner_options(opts)
          end

        assert {:ok, output} = Audio.run(executable, arguments, runner)
        {mode, candidate, output}
      end

    assert {:untapped, untapped_path, untapped_output} =
             Enum.find(outputs, &match?({:untapped, _path, _output}, &1))

    assert {:tapped, tapped_path, tapped_output} =
             Enum.find(outputs, &match?({:tapped, _path, _output}, &1))

    # equivalent loudnorm observations and equivalent verified audio
    assert FFmpeg.encode_stats(tapped_output.stdout) ==
             FFmpeg.encode_stats(untapped_output.stdout)

    assert audio_digest(tapped_path, "mp3") == audio_digest(untapped_path, "mp3")
    assert_decodes(tapped_path, "mp3")
    assert_decodes(untapped_path, "mp3")
  end

  test "an encode copying attached artwork never reports a position, for MP3 and AAC", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    for {extension, demuxer} <- [{"mp3", "mp3"}, {"m4a", "mov"}] do
      codec = if extension == "mp3", do: "libmp3lame", else: "aac"
      fixture = MediaFixtures.decorated(root, extension, codec, measurable: true)

      reference =
        stage!(storage_root, fixture, "book-#{extension}.#{extension}", "Art #{extension}")

      metadata = %{title: "Art #{extension}", author: @author}

      assert {:ok, contract, source} =
               SourceContract.build(reference, full_metadata(metadata), root: storage_root)

      assert contract.expected_artwork.status == :supported

      candidate = Path.join(root, "art-encode.#{extension}")
      opts = [diagnostic_limit: 0, on_progress: progress_tap()]

      arguments =
        FFmpeg.encode_arguments(
          source,
          contract,
          contract.measurement,
          candidate,
          contract.expected_tags,
          contract.expected_artwork,
          opts
        )

      # the artwork copy really is part of this encode
      assert Enum.any?(arguments, &(&1 == "0:v:0"))

      ffmpeg = System.find_executable("ffmpeg")

      assert {:ok, _output} =
               Audio.run(ffmpeg, arguments, FFmpeg.tracked_runner_options(opts, :encode))

      # the exempt reports succeed even at a zero diagnostic budget, and no
      # position ever moves: the picture is not an audio position
      assert pass_positions() == %{}
      assert_decodes(candidate, demuxer)
    end
  end

  # The validated metadata shape the contract builder reads directly.
  defp full_metadata(metadata) do
    Map.merge(%{series: nil, source_url: nil}, metadata)
  end

  # The pass tags in the order their events arrived, compressed to one
  # entry per pass. Positions and clears share the ordering, so the first
  # event of a pass is enough.
  defp pass_order do
    []
    |> collect_pass_events()
    |> Enum.map(fn {pass, _event} -> pass end)
    |> Enum.dedup()
  end

  # The latest live position of each pass that reported one.
  defp pass_positions do
    []
    |> collect_pass_events()
    |> Enum.filter(fn {_pass, event} -> match?({:position, _us}, event) end)
    |> Map.new(fn {pass, {:position, us}} -> {pass, us} end)
  end

  defp collect_pass_events(acc) do
    receive do
      {:pass_event, pass, event} -> collect_pass_events([{pass, event} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # The tapped callback forwards pass and event here.
  defp progress_tap do
    test = self()
    fn pass, _runner_pid, event -> send(test, {:pass_event, pass, event}) end
  end

  # A test-owned wrapper that writes one well-formed progress report to the
  # diagnostic stream ahead of the real ffmpeg output of every invocation.
  # The report shapes are the exact bytes the pinned ffmpeg prints.
  defp reporting_wrapper(root) do
    path = Path.join(root, "reporting-ffmpeg")
    ffmpeg = System.find_executable("ffmpeg")

    File.write!(path, """
    #!/bin/sh
    printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
    exec '#{ffmpeg}' "$@"
    """)

    File.chmod!(path, 0o700)
    path
  end
end
