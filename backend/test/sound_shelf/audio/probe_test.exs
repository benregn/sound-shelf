defmodule SoundShelf.Audio.ProbeTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Audio.Probe
  alias SoundShelf.Audio.Runner
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "runner passes literal arguments without a shell or inherited stdin" do
    assert {:ok, %{stdout: "$(echo injected); *\n", stderr: ""}} =
             Runner.run("/bin/echo", ["$(echo injected); *"])

    assert {:ok, %{stdout: ""}} = Runner.run("/bin/cat", [])
  end

  test "runner rejects nonzero exits without returning private diagnostics" do
    assert {:error, :command_failed} = Runner.run("/bin/ls", ["/private/not-a-real-file"])
  end

  test "runner rejects nonfinite or negative resource bounds" do
    for opts <- [[timeout: :infinity], [output_limit: -1], [diagnostic_limit: :infinity]] do
      assert {:error, :invalid_limits} = Runner.run("/bin/echo", ["test"], opts)
    end
  end

  test "progress callbacks arrive from split and coalesced frames before exit", %{tmp_dir: root} do
    gate = Path.join(root, "gate")
    File.mkdir_p!(gate)

    # The fake emits one frame split across a handshake boundary, stays
    # alive for it, then writes two coalesced frames and its result.
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_' >&2
      wait_for_gate '#{Path.join(gate, "one")}'
      printf 'time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=2000000\\nout_time_ms=2000000\\nout_time=00:00:02.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\nbitrate=N/A\\ntotal_size=N/A\\nout_time_us=3000000\\nout_time_ms=3000000\\nout_time=00:00:03.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      printf '{"input_i":"-20.0"}'
      exit 0
      """)

    tap = progress_tap()

    task =
      Task.async(fn ->
        Runner.run(executable, [], on_ffmpeg_progress: tap, timeout: 10_000)
      end)

    refute_receive {:progress, _pid, _event}, 200
    gate |> Path.join("one") |> File.touch!()

    assert_receive {:progress, pid, {:position, 1_000_000}}, 3_000
    assert_receive {:progress, ^pid, {:position, 2_000_000}}, 3_000
    assert_receive {:progress, ^pid, {:position, 3_000_000}}, 3_000
    assert_receive {:progress, ^pid, :clear}, 3_000

    assert {:ok, output} = Task.await(task, 5_000)
    assert output.stdout == ~s({"input_i":"-20.0"})
    # without a final frame the latest intermediate report stays parked
    assert output.stderr =~ "out_time_us=3000000"
    refute output.stderr =~ "out_time_us=1000000"
    refute output.stderr =~ "out_time_us=2000000"
  end

  test "progress positions reject malformed, regressing and duplicate values", %{tmp_dir: root} do
    frames = [
      {"1000000", true},
      {"2000000", true},
      {"1000000", false},
      {"2000000", false},
      {"0", false},
      {"-5", false},
      {"N/A", false},
      {"9223372036854775808", false},
      {"3000000junk", false},
      {"3000000", true}
    ]

    # real newlines inside the single-quoted shell string: printf '%s'
    # does not interpret backslash escapes in its argument
    body =
      Enum.map_join(frames, fn {position, _live} ->
        "bitrate=N/A\ntotal_size=N/A\nout_time_us=#{position}\nout_time_ms=#{position}\nout_time=00:00:01.000000\ndup_frames=0\ndrop_frames=0\nspeed=1.0x\nprogress=continue\n"
      end)

    executable =
      progress_fake(root, """
      printf '%s' '#{body}' >&2
      exit 0
      """)

    assert {:ok, _output} =
             Runner.run(executable, [], on_ffmpeg_progress: progress_tap(), timeout: 5_000)

    assert positions_of(collected_events()) == [1_000_000, 2_000_000, 3_000_000]
  end

  test "progress end clears and freezes the positions of its invocation", %{tmp_dir: root} do
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=2000000\\nout_time_ms=2000000\\nout_time=00:00:02.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=end\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=3000000\\nout_time_ms=3000000\\nout_time=00:00:03.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      exit 0
      """)

    assert {:ok, output} =
             Runner.run(executable, [], on_ffmpeg_progress: progress_tap(), timeout: 5_000)

    # the position of the end frame is never live and no sample is
    # accepted after it; the latest recognized report stays parked
    events = collected_events()
    assert positions_of(events) == [1_000_000]
    assert clears_of(events) == [:clear, :clear]
    assert output.stderr =~ "out_time_us=3000000"
    refute output.stderr =~ "out_time_us=1000000"
    refute output.stderr =~ "out_time_us=2000000"
  end

  test "progress clears on nonzero exit", %{tmp_dir: root} do
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      exit 3
      """)

    assert {:error, :command_failed} =
             Runner.run(executable, [], on_ffmpeg_progress: progress_tap(), timeout: 5_000)

    events = collected_events()
    assert positions_of(events) == [1_000_000]
    assert clears_of(events) == [:clear]
  end

  test "progress clears on timeout before termination", %{tmp_dir: root} do
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      exec sleep 30
      """)

    assert {:error, :timeout} =
             Runner.run(executable, [],
               on_ffmpeg_progress: progress_tap(),
               timeout: 500
             )

    events = collected_events()
    assert positions_of(events) == [1_000_000]
    assert clears_of(events) == [:clear]
  end

  test "progress clears when the caller dies", %{tmp_dir: root} do
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      exec sleep 30
      """)

    tap = progress_tap()

    caller =
      spawn(fn ->
        Runner.run(executable, [], on_ffmpeg_progress: tap, timeout: 30_000)
      end)

    on_exit(fn -> Process.exit(caller, :kill) end)

    assert_receive {:progress, _pid, {:position, 1_000_000}}, 3_000
    Process.exit(caller, :kill)
    assert_receive {:progress, _pid, :clear}, 3_000
  end

  test "progress-only stderr succeeds at a zero diagnostic limit and keeps the final timestamp",
       %{tmp_dir: root} do
    executable =
      progress_fake(root, """
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=1000000\\nout_time_ms=1000000\\nout_time=00:00:01.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=2000000\\nout_time_ms=2000000\\nout_time=00:00:02.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=continue\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=12000000\\nout_time_ms=12000000\\nout_time=00:00:12.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=  67x\\nprogress=end\\n' >&2
      printf '{"input_i":"-20.0"}'
      exit 0
      """)

    assert {:ok, output} =
             Runner.run(executable, [],
               on_ffmpeg_progress: progress_tap(),
               diagnostic_limit: 0,
               timeout: 5_000
             )

    assert output.stdout == ~s({"input_i":"-20.0"})

    # the intermediate reports are gone; the real-shaped final report keeps
    # the final timestamp exactly where the diagnostic readers expect it
    assert output.stderr ==
             "bitrate=N/A\ntotal_size=N/A\nout_time_us=12000000\nout_time_ms=12000000\nout_time=00:00:12.000000\ndup_frames=0\ndrop_frames=0\nspeed=  67x\nprogress=end\n"

    # the untapped invocation charges every byte of the same output
    assert {:error, :output_limit} =
             Runner.run(executable, [], diagnostic_limit: 0, timeout: 5_000)
  end

  test "genuine diagnostics charge the tight limit beside exempt progress frames", %{
    tmp_dir: root
  } do
    # diagnostic before the frame, diagnostic after it: the frame is exempt
    # and returns to its byte offset between them.
    executable =
      progress_fake(root, """
      printf 'aa\\n' >&2
      printf 'bitrate=N/A\\ntotal_size=N/A\\nout_time_us=12000000\\nout_time_ms=12000000\\nout_time=00:00:12.000000\\ndup_frames=0\\ndrop_frames=0\\nspeed=1.0x\\nprogress=end\\n' >&2
      printf 'bbb\\n' >&2
      exit 0
      """)

    assert {:ok, output} =
             Runner.run(executable, [],
               on_ffmpeg_progress: progress_tap(),
               diagnostic_limit: 7,
               timeout: 5_000
             )

    assert output.stderr ==
             "aa\nbitrate=N/A\ntotal_size=N/A\nout_time_us=12000000\nout_time_ms=12000000\nout_time=00:00:12.000000\ndup_frames=0\ndrop_frames=0\nspeed=1.0x\nprogress=end\nbbb\n"

    # one byte less of allowance fails the invocation at the runner boundary
    assert {:error, :output_limit} =
             Runner.run(executable, [],
               on_ffmpeg_progress: progress_tap(),
               diagnostic_limit: 6,
               timeout: 5_000
             )

    # without the tap the same bytes are ordinary diagnostics and the same
    # limit fails the invocation as well
    assert {:error, :output_limit} =
             Runner.run(executable, [], diagnostic_limit: 7, timeout: 5_000)
  end

  test "the untapped capture path keeps every progress byte", %{tmp_dir: root} do
    frame =
      "bitrate=N/A\ntotal_size=N/A\nout_time_us=1000000\nout_time_ms=1000000\nout_time=00:00:01.000000\ndup_frames=0\ndrop_frames=0\nspeed=1.0x\nprogress=continue\n"

    executable =
      progress_fake(root, """
      printf '%s' '#{frame}' >&2
      printf '%s' '#{frame}' >&2
      exit 0
      """)

    assert {:ok, output} = Runner.run(executable, [], timeout: 5_000)
    assert output.stderr == frame <> frame
  end

  test "progress frames of the video form are parked without a position", %{tmp_dir: root} do
    # An encode with attached art reports N/A for the whole pass: nothing
    # ever becomes a live position, but the final report stays parked.
    executable =
      progress_fake(root, """
      printf 'frame=1\\nfps=1.00\\nstream_0_1_q=-1.0\\nbitrate=N/A\\ntotal_size=231967\\nout_time_us=N/A\\nout_time_ms=N/A\\nout_time=N/A\\ndup_frames=0\\ndrop_frames=0\\nspeed=N/A\\nprogress=continue\\n' >&2
      printf 'frame=1\\nfps=0.07\\nstream_0_1_q=-1.0\\nbitrate=N/A\\ntotal_size=3467018\\nout_time_us=N/A\\nout_time_ms=N/A\\nout_time=N/A\\ndup_frames=0\\ndrop_frames=0\\nspeed=N/A\\nprogress=end\\n' >&2
      exit 0
      """)

    assert {:ok, output} =
             Runner.run(executable, [],
               on_ffmpeg_progress: progress_tap(),
               diagnostic_limit: 0,
               timeout: 5_000
             )

    assert positions_of(collected_events()) == []
    assert output.stderr =~ "progress=end"
    refute output.stderr =~ "fps=1.00"
  end

  # A test-owned fake executable whose stderr script can block on gate
  # files the test creates, so frame splits are explicit handshakes and
  # never timing-dependent sleeps.
  defp progress_fake(root, script) do
    path = Path.join(root, "progress-fake-#{System.unique_integer([:positive])}")

    File.write!(path, """
    #!/bin/sh
    wait_for_gate() {
      while [ ! -f "$1" ]; do sleep 0.01; done
    }
    #{script}
    """)

    File.chmod!(path, 0o700)
    path
  end

  # The tapped callback forwards every event here with its runner pid.
  defp progress_tap do
    test = self()
    &send(test, {:progress, &1, &2})
  end

  # Every tapped event in order. Draining once keeps positions and clears
  # in their arrival order instead of consuming one kind while looking
  # for the other.
  defp collected_events(acc \\ []) do
    receive do
      {:progress, _pid, event} -> collected_events([event | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp positions_of(events) do
    events
    |> Enum.filter(&match?({:position, _position}, &1))
    |> Enum.map(fn {:position, position} -> position end)
  end

  defp clears_of(events), do: Enum.filter(events, &(&1 == :clear))

  test "output limit kills and reaps a TERM-resistant child", %{
    tmp_dir: root
  } do
    executable = Path.join(root, "ignore-term-output")

    # Install the trap before crossing the output limit, so cleanup cannot
    # race with shell startup.
    File.write!(
      executable,
      "#!/bin/sh\ntrap '' TERM\nwhile :; do printf '0123456789abcdef0123456789abcdef'; done\n"
    )

    File.chmod!(executable, 0o700)
    observer = self()

    task =
      Task.async(fn ->
        Runner.run(executable, [], output_limit: 128, observer: observer)
      end)

    assert_receive {:media_process_started, _runner, child, os_pid}, 3_000
    on_exit(fn -> cleanup_owned_child(child) end)

    assert {:error, :output_limit} = Task.await(task, 7_000)
    assert_dead(os_pid)
  end

  test "timeout acknowledges OS termination before returning" do
    observer = self()

    task =
      Task.async(fn -> Runner.run("/bin/sleep", ["60"], timeout: 100, observer: observer) end)

    assert_receive {:media_process_started, _runner, _child, os_pid}
    assert {:error, :timeout} = Task.await(task)
    assert_dead(os_pid)
  end

  test "caller exit terminates and reaps its child" do
    observer = self()
    caller = spawn(fn -> Runner.run("/bin/sleep", ["60"], observer: observer) end)
    on_exit(fn -> Process.exit(caller, :kill) end)
    assert_receive {:media_process_started, runner, child, os_pid}
    ref = Process.monitor(runner)
    child_ref = Process.monitor(child)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^child_ref, :process, ^child, _}, 3_000
    assert_receive {:DOWN, ^ref, :process, ^runner, _}, 3_000
    assert_dead(os_pid)
  end

  test "abrupt runner death is contained by the native linked owner" do
    observer = self()
    task = Task.async(fn -> Runner.run("/bin/sleep", ["60"], observer: observer) end)
    assert_receive {:media_process_started, runner, child, os_pid}
    ref = Process.monitor(child)
    Process.exit(runner, :kill)
    assert {:error, :runner_failed} = Task.await(task)
    assert_receive {:DOWN, ^ref, :process, ^child, _}, 3_000
    # Linked-owner death triggers native cleanup asynchronously, unlike the
    # runner's acknowledged timeout/caller-exit path. Bound that cleanup too.
    assert_eventually_dead(os_pid, System.monotonic_time(:millisecond) + 3_000)
  end

  test "managed application shutdown reaps OS children in an isolated VM" do
    code = """
    {:ok, _} = Application.ensure_all_started(:erlexec)
    {:ok, _, os_pid} = :exec.run(["/bin/sleep", "60"], [group: 0, kill_timeout: 1])
    IO.puts("OWNED_CHILD=" <> Integer.to_string(os_pid))
    :ok = Application.stop(:erlexec)
    """

    ebin = :erlexec |> :code.lib_dir() |> to_string() |> Path.join("ebin")

    assert {:ok, %{stdout: output}} =
             "elixir"
             |> System.find_executable()
             |> Runner.run(
               ["--erl", "+S 2:2", "-pa", ebin, "-e", code],
               timeout: 20_000
             )

    [_match, os_pid] = Regex.run(~r/OWNED_CHILD=(\d+)/, output)
    assert_dead(String.to_integer(os_pid))
  end

  test "supported local MP3 and M4A return narrow media information", %{tmp_dir: root} do
    for {extension, encoder, codec} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "aac"}] do
      path = Path.join(root, "tone.#{extension}")
      generate(path, encoder)
      assert {:ok, media} = Probe.probe(path)
      assert is_struct(media, Probe.Result)
      assert media.codec == codec
      assert media.duration > 0
      assert media.tags["title"] == "Test tone"

      assert [%{codec: ^codec, type: "audio", sample_rate: sample_rate} | _other_streams] =
               media.streams

      assert is_integer(sample_rate) and sample_rate > 0
      assert is_struct(hd(media.streams), Probe.Stream)
      assert media.chapters == []
      assert media.artwork == []
      refute Map.has_key?(media, :filename)
    end
  end

  test "probe reports real tags, chapters and attached artwork", %{tmp_dir: root} do
    for {extension, codec} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      path = MediaFixtures.decorated(root, extension, codec)
      assert {:ok, media} = Probe.probe(path)
      assert media.tags["title"] == "Tagged tone"
      assert media.tags["comment"] == "RIFFdataWAVE"
      assert [%{"tags" => %{"title" => "Opening"}}] = media.chapters
      assert [%{"codec_type" => "video", "disposition" => %{"attached_pic" => 1}}] = media.artwork
      assert [%{type: "audio", sample_rate: sample_rate} | _other_streams] = media.streams
      assert is_integer(sample_rate) and sample_rate > 0
      assert Enum.any?(media.streams, &match?(%{type: "video", sample_rate: nil}, &1))
    end
  end

  test "probe reports a generated attached GIF picture with its own codec", %{tmp_dir: root} do
    path = MediaFixtures.decorated(root, "mp3", "libmp3lame", image: :gif)
    assert {:ok, media} = Probe.probe(path)

    assert [%{"codec_name" => "gif", "disposition" => %{"attached_pic" => 1}}] =
             media.artwork
  end

  test "rejects MP3 audio wrapped in a WAV container", %{tmp_dir: root} do
    path = MediaFixtures.wav_wrapped_mp3(root)

    assert {:error, _reason} = Probe.probe(path)
  end

  test "extensions and MIME are not proof of codec or container", %{tmp_dir: root} do
    source = Path.join(root, "tone.mp3")
    generate(source, "libmp3lame")
    disguised = Path.join(root, "tone.m4a")
    File.cp!(source, disguised)
    assert {:error, _reason} = Probe.probe(disguised)
    assert {:error, :unsupported_format} = root |> Path.join("tone.wav") |> Probe.probe()
    File.write!(disguised, "not audio")
    assert {:error, _reason} = Probe.probe(disguised)
  end

  test "raw ADTS AAC renamed .m4a is not accepted as an MPEG-4 upload", %{tmp_dir: root} do
    adts = MediaFixtures.audio(root, "aac", "aac")
    disguised = Path.join(root, "adts.m4a")
    File.cp!(adts, disguised)
    assert {:error, _reason} = Probe.probe(disguised)
  end

  test "probe enforces the structured-output cap", %{tmp_dir: root} do
    path = MediaFixtures.audio(root, "mp3", "libmp3lame")
    assert {:error, :output_limit} = Probe.probe(path, output_limit: 16)
  end

  test "probe bounds and discards private failure diagnostics", %{tmp_dir: root} do
    executable = Path.join(root, "private-probe")

    File.write!(
      executable,
      "#!/bin/sh\nprintf '%s' '/private/path https://example.invalid/?token=hidden' >&2\nexit 1\n"
    )

    File.chmod!(executable, 0o700)
    input = Path.join(root, "input.mp3")

    assert {:error, :command_failed} =
             Probe.probe(input, executable: executable)

    assert {:error, :output_limit} =
             Probe.probe(input,
               executable: executable,
               diagnostic_limit: 16
             )
  end

  test "wrong codec in a valid M4A container is rejected", %{tmp_dir: root} do
    path = Path.join(root, "lossless.m4a")
    generate(path, "alac")
    assert {:error, :invalid_media} = Probe.probe(path)
  end

  test "AAC in a QuickTime MOV is not accepted as an MPEG-4 upload", %{tmp_dir: root} do
    path = Path.join(root, "quicktime.m4a")

    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=0.3",
          "-c:a",
          "aac",
          "-f",
          "mov",
          path
        ],
        stderr_to_stdout: true
      )

    assert {:error, :invalid_media} = Probe.probe(path)
  end

  test "MOV external aliases cannot read an unrelated FIFO sentinel", %{tmp_dir: root} do
    book = Path.join(root, "book")
    outside = Path.join(root, "outside")
    File.mkdir_p!(book)
    File.mkdir_p!(outside)
    source = MediaFixtures.audio(book, "m4a", "aac")
    sentinel = Path.join(outside, "sentinel")
    {_output, 0} = System.cmd("mkfifo", [sentinel])
    hostile = MediaFixtures.external_reference(source, Path.join(book, "alias.m4a"), sentinel)

    # Positive control: the same alias really tries to open our sentinel and
    # blocks. The fixture must exercise drefs, not merely contain a path string.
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

    assert {:error, :invalid_media} = Probe.probe(hostile, timeout: 2_000)
  end

  test "disguised concat playlists cannot read a sibling sentinel", %{tmp_dir: root} do
    book = Path.join(root, "book")
    outside = Path.join(root, "outside")
    File.mkdir_p!(book)
    File.mkdir_p!(outside)
    sentinel = Path.join(outside, "sentinel")
    {_output, 0} = System.cmd("mkfifo", [sentinel])
    File.ln_s!(sentinel, Path.join(book, "sentinel"))
    # A safe-looking relative concat reference can follow a symlink. Concat's
    # default safe=1 is not a replacement for forcing the approved demuxer.
    playlist = "ffconcat version 1.0\nfile 'sentinel'\n"

    for extension <- ["mp3", "m4a"] do
      path = Path.join(book, "hostile.#{extension}")
      File.write!(path, playlist)
      assert {:error, :command_failed} = Probe.probe(path, timeout: 2_000)
    end

    assert {:error, :timeout} =
             "ffprobe"
             |> System.find_executable()
             |> Runner.run(
               [
                 "-v",
                 "error",
                 "-f",
                 "concat",
                 "-show_streams",
                 "-i",
                 Path.join(book, "hostile.mp3")
               ],
               timeout: 500
             )
  end

  test "disguised HLS cannot contact a test-owned loopback listener", %{tmp_dir: root} do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)
    path = Path.join(root, "playlist.mp3")

    File.write!(
      path,
      "#EXTM3U\n#EXT-X-TARGETDURATION:1\n#EXTINF:1,\nhttp://127.0.0.1:#{port}/segment.mp3\n#EXT-X-ENDLIST\n"
    )

    assert {:error, :command_failed} = Probe.probe(path, timeout: 2_000)
    assert {:error, :timeout} = :gen_tcp.accept(listener, 50)

    # Prove the playlist points at a reachable listener when not constrained.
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
                 path
               ],
               timeout: 2_000
             )

    assert :connected = Task.await(responder)
  end

  test "rejects autodetected format names that are not strings", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    for format_name <- [42, ["mp3"], nil] do
      assert {:error, :invalid_media} =
               probe_json(root, %{"format" => %{"format_name" => format_name}}, input)
    end
  end

  test "malformed and wrongly shaped JSON are rejected safely", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    for {body, index} <-
          Enum.with_index([
            "not json",
            "null",
            "[]",
            ~s({"format":{},"streams":[null]}),
            ~s({"format":{"format_name":"mp3","duration":"1"},"streams":[{"index":0,"codec_type":"audio","codec_name":"mp3","sample_rate":"44100","channels":1},null]}),
            ~s({"format":{"format_name":"mp3","duration":"1","tags":[]},"streams":[{"index":0,"codec_type":"audio","codec_name":"mp3","sample_rate":"44100","channels":1}]}),
            ~s({"format":{"format_name":"mp3","duration":"1"},"streams":[{"index":0,"codec_type":"audio","codec_name":"mp3","sample_rate":"44100","channels":1}],"chapters":{}}),
            ~s({"format":{"format_name":"mp3","duration":{}},"streams":[{"codec_type":"audio","codec_name":"mp3"}]})
          ]) do
      executable = Path.join(root, "probe-#{index}")
      File.write!(executable, "#!/bin/sh\nprintf '%s' '#{body}'\n")
      File.chmod!(executable, 0o700)

      assert {:error, :invalid_media} = Probe.probe(input, executable: executable)
    end
  end

  test "schema defaults apply only to absent fields, not explicit null", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    data = probe_data()

    assert {:ok, %{tags: %{}, chapters: [], artwork: [], streams: [%{tags: %{}}]}} =
             probe_json(root, data, input)

    for invalid <- [
          put_in(data, ["format", "tags"], nil),
          put_in(data, ["format", "tags"], %{"private-token" => 42}),
          Map.put(data, "chapters", nil),
          put_in(data, ["streams", Access.at(0), "tags"], nil),
          put_in(data, ["streams", Access.at(0), "tags"], %{"title" => false}),
          put_in(data, ["streams", Access.at(0), "disposition"], nil),
          put_in(data, ["streams", Access.at(0), "index"], "0"),
          put_in(data, ["streams", Access.at(0), "channels"], "1"),
          put_in(data, ["streams", Access.at(0), "sample_rate"], 44_100),
          put_in(data, ["streams", Access.at(0), "sample_rate"], "not-a-rate"),
          put_in(data, ["streams", Access.at(0), "sample_rate"], "0"),
          put_in(data, ["streams", Access.at(0), "sample_rate"], "-44100"),
          Map.put(data, "chapters", [%{"id" => 1, "start_time" => 0.0, "end_time" => 1.0}]),
          put_in(data, ["format", "duration"], 1.0)
        ] do
      assert {:error, :invalid_media} = probe_json(root, invalid, input)
    end
  end

  test "schema preserves raw chapter and artwork fields and projected stream values", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    chapter = %{"id" => 7, "start_time" => "0.0", "end_time" => "1.0", "extra" => ["retained"]}

    artwork = %{
      "index" => 1,
      "codec_type" => "video",
      "codec_name" => "png",
      "disposition" => %{"attached_pic" => 1, "extra" => "retained"},
      "extra" => true
    }

    data =
      probe_data() |> Map.put("chapters", [chapter]) |> Map.update!("streams", &(&1 ++ [artwork]))

    assert {:ok, media} = probe_json(root, data, input)
    assert media.chapters == [chapter]
    assert media.artwork == [artwork]

    assert [%{sample_rate: 44_100, channels: 1}, %{codec: "png", sample_rate: nil, tags: %{}}] =
             media.streams

    refute media.streams |> List.last() |> Map.has_key?(:extra)

    assert {:error, :invalid_media} =
             probe_json(root, Map.put(data, "chapters", [%{chapter | "end_time" => "-1"}]), input)

    assert {:error, :invalid_media} =
             probe_json(
               root,
               Map.put(data, "streams", data["streams"] ++ [hd(data["streams"])]),
               input
             )
  end

  test "rejects reversed nonnegative chapter intervals but accepts ordered and equal intervals",
       %{
         tmp_dir: root
       } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    reversed = %{
      "id" => 8,
      "start_time" => "2.0",
      "end_time" => "1.0",
      "extra" => ["retained"]
    }

    assert {:error, :invalid_media} =
             probe_json(root, Map.put(probe_data(), "chapters", [reversed]), input)

    ordered = %{reversed | "start_time" => "1.0", "end_time" => "2.0"}

    assert {:ok, %{chapters: [^ordered]}} =
             probe_json(root, Map.put(probe_data(), "chapters", [ordered]), input)

    equal = %{reversed | "start_time" => "2.0", "end_time" => "2.0"}

    assert {:ok, %{chapters: [^equal]}} =
             probe_json(root, Map.put(probe_data(), "chapters", [equal]), input)
  end

  defp probe_data do
    %{
      "format" => %{"format_name" => "mp3", "duration" => "1.0"},
      "streams" => [
        %{
          "index" => 0,
          "codec_type" => "audio",
          "codec_name" => "mp3",
          "sample_rate" => "44100",
          "channels" => 1
        }
      ]
    }
  end

  defp probe_json(root, data, input) do
    executable = Path.join(root, "json-probe")
    File.write!(executable <> ".json", Jason.encode!(data))
    File.write!(executable, ~s|#!/bin/sh\nexec /bin/cat "${0}.json"\n|)
    File.chmod!(executable, 0o700)
    Probe.probe(input, executable: executable)
  end

  defp assert_eventually_dead(os_pid, deadline) do
    {_output, status} =
      System.cmd("/bin/kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    if status == 0 do
      assert System.monotonic_time(:millisecond) < deadline

      receive do
      after
        10 -> assert_eventually_dead(os_pid, deadline)
      end
    end
  end

  defp cleanup_owned_child(child) do
    ref = Process.monitor(child)
    :exec.kill(child, :sigkill)

    receive do
      {:DOWN, ^ref, :process, ^child, _reason} -> :ok
    after
      3_000 -> Process.demonitor(ref, [:flush])
    end
  end

  defp assert_dead(os_pid) do
    assert {_output, status} =
             System.cmd("/bin/kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    assert status != 0
  end

  defp generate(path, codec) do
    {_output, 0} =
      System.cmd(
        "ffmpeg",
        [
          "-nostdin",
          "-v",
          "error",
          "-f",
          "lavfi",
          "-i",
          "sine=duration=0.3",
          "-c:a",
          codec,
          "-metadata",
          "title=Test tone",
          path
        ],
        stderr_to_stdout: true
      )
  end
end
