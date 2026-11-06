defmodule SoundShelf.FixtureCatalogueTest do
  @moduledoc """
  Isolation, identity, failure and lifecycle coverage for the generated-input
  catalogue.

  Most tests use deterministic injected generators on anonymous instances, so
  they do not run FFmpeg or touch the suite-wide catalogue. The real-media
  contract checks at the end exercise the actual helper recipes.

  Generation runs inside a spawned child in the catalogue, so a generator can
  never be released by messaging the server; barriers rendezvous through the
  filesystem instead.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Audio
  alias SoundShelf.FixtureCatalogue
  alias SoundShelf.MediaFixtures

  @moduletag :catalogue
  @moduletag :tmp_dir

  defp start_catalogue(root, opts \\ []) do
    spec =
      Supervisor.child_spec({FixtureCatalogue, [name: nil, scratch_parent: root] ++ opts},
        id: make_ref()
      )

    start_supervised!(spec)
  end

  defp write_once(contents) do
    test_pid = self()

    fn path ->
      send(test_pid, {:generated, path})
      File.write!(path, contents)
      :ok
    end
  end

  # A cross-process barrier for injected generators: the generation child has
  # its own mailbox, so tests release it by creating a file it polls for.
  defp wait_for_file(path) do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(2)
      wait_for_file(path)
    end
  end

  test "repeated identical requests generate once and return identical bytes", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    recipe = %{family: :fake, marker: 1}

    assert {:ok, "payload"} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once("payload"))

    assert {:ok, "payload"} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once("other"))

    assert_received {:generated, _path}
    refute_received {:generated, _path}
    assert %{generated: 1, hits: 1, requests: 2} = FixtureCatalogue.stats(catalogue)
  end

  test "recipe identity comes from the resolved term, not a label", %{tmp_dir: root} do
    catalogue = start_catalogue(root)

    distinct =
      for {contents, recipe} <- [
            {"one", %{family: :fake, marker: 1}},
            {"two", %{family: :fake, marker: 2}},
            {"three", %{family: :other, marker: 1}}
          ] do
        assert {:ok, bytes} =
                 FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once(contents))

        bytes
      end

    assert distinct == ["one", "two", "three"]

    # An equivalent resolved term hits; a changed field misses.
    assert {:ok, "one"} =
             FixtureCatalogue.fetch(%{family: :fake, marker: 1},
               server: catalogue,
               generate: write_once("alias")
             )

    assert %{generated: 3, hits: 1} = FixtureCatalogue.stats(catalogue)
  end

  test "simultaneous first requests produce one successful generation", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    test_pid = self()
    recipe = %{family: :fake, barrier: true}
    release = Path.join(root, "release")

    generator = fn path ->
      send(test_pid, :generation_started)
      wait_for_file(release)
      File.write!(path, "shared")
      :ok
    end

    tasks =
      for index <- 1..6 do
        Task.async(fn ->
          send(test_pid, {:calling, index})
          FixtureCatalogue.fetch(recipe, server: catalogue, generate: generator)
        end)
      end

    for _index <- 1..6, do: assert_receive({:calling, _index})
    assert_receive :generation_started

    File.touch!(release)
    assert tasks |> Task.await_many(15_000) |> Enum.all?(&(&1 == {:ok, "shared"}))
    assert %{generated: 1, hits: 5, requests: 6} = FixtureCatalogue.stats(catalogue)
  end

  test "concurrent requests for distinct recipes do not alias", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    test_pid = self()

    generator = fn marker, contents ->
      fn path ->
        send(test_pid, {:generated, marker})
        File.write!(path, contents)
        :ok
      end
    end

    tasks =
      for {recipe, marker, contents} <- [
            {%{family: :fake, marker: 1}, :one, "bytes-one"},
            {%{family: :fake, marker: 2}, :two, "bytes-two"}
          ] do
        Task.async(fn ->
          FixtureCatalogue.fetch(recipe,
            server: catalogue,
            generate: generator.(marker, contents)
          )
        end)
      end

    results = tasks |> Task.await_many(15_000) |> Enum.sort()
    assert results == [{:ok, "bytes-one"}, {:ok, "bytes-two"}]
    assert_received {:generated, :one}
    assert_received {:generated, :two}
    assert %{generated: 2} = FixtureCatalogue.stats(catalogue)
  end

  test "fetched bytes stay private: one consumer's files cannot disturb the catalogue or others",
       %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    recipe = %{family: :fake, marker: :isolation}

    assert {:ok, bytes} =
             FixtureCatalogue.fetch(recipe,
               server: catalogue,
               generate: write_once("source bytes")
             )

    first = Path.join(root, "first/copy.bin")
    second = Path.join(root, "second/copy.bin")
    third = Path.join(root, "third/copy.bin")
    first |> Path.dirname() |> File.mkdir_p!()
    second |> Path.dirname() |> File.mkdir_p!()
    third |> Path.dirname() |> File.mkdir_p!()
    File.write!(first, bytes, [:exclusive])
    File.write!(second, bytes, [:exclusive])

    first_stat = File.stat!(first)
    second_stat = File.stat!(second)
    assert first_stat.type == :regular
    assert second_stat.type == :regular
    assert first_stat.inode != second_stat.inode

    # Mutating, chmodding and deleting one copy leaves the other intact, and
    # the catalogue still hands out the original bytes.
    File.write!(first, "corrupted")
    File.chmod!(first, 0o400)
    first |> Path.dirname() |> File.rm_rf!()

    assert File.read!(second) == bytes

    assert {:ok, ^bytes} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once("other"))

    File.write!(third, bytes, [:exclusive])
    assert File.read!(third) == "source bytes"
  end

  test "failed generation stores nothing, reports the caller and retries", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    recipe = %{family: :fake, marker: :failure}
    test_pid = self()

    failing = fn _path ->
      send(test_pid, {:attempted, :failing})
      {:error, :boom}
    end

    assert {:error, :boom} = FixtureCatalogue.fetch(recipe, server: catalogue, generate: failing)
    assert %{generated: 0, attempts: 1, entries: 0} = FixtureCatalogue.stats(catalogue)

    raising = fn _path -> raise "generator exploded" end

    assert {:error, {RuntimeError, "generator exploded"}} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: raising)

    assert %{generated: 0, attempts: 2, entries: 0} = FixtureCatalogue.stats(catalogue)

    lying = fn _path -> :ok end

    assert {:error, {:generated_file_unreadable, :enoent}} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: lying)

    # A failed recipe leaves the catalogue usable for itself and others.
    assert {:ok, "recovered"} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once("recovered"))

    assert {:ok, "other"} =
             FixtureCatalogue.fetch(%{family: :fake, marker: :other},
               server: catalogue,
               generate: write_once("other")
             )

    assert_received {:attempted, :failing}
    assert %{generated: 2, attempts: 5} = FixtureCatalogue.stats(catalogue)
  end

  test "fetch! raises clearly on generation failure", %{tmp_dir: root} do
    catalogue = start_catalogue(root)

    assert_raise RuntimeError, ~r/fixture generation failed/, fn ->
      FixtureCatalogue.fetch!(%{family: :fake},
        server: catalogue,
        generate: fn _path -> {:error, :nope} end
      )
    end
  end

  test "failed generation removes its partial file", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    test_pid = self()

    partial = fn path ->
      send(test_pid, {:partial, path})
      File.write!(path, "half")
      {:error, :boom}
    end

    assert {:error, :boom} =
             FixtureCatalogue.fetch(%{family: :fake}, server: catalogue, generate: partial)

    assert_received {:partial, path}
    refute File.exists?(path)
  end

  test "a stuck generation is bounded and later requests are not blocked forever",
       %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    cached = %{family: :fake, marker: :cached}
    stuck = %{family: :fake, marker: :stuck}

    assert {:ok, "warm"} =
             FixtureCatalogue.fetch(cached, server: catalogue, generate: write_once("warm"))

    hanging = fn _path -> Process.sleep(:infinity) end

    miss =
      Task.async(fn ->
        FixtureCatalogue.fetch(stuck,
          server: catalogue,
          generate: hanging,
          generate_timeout: 100
        )
      end)

    # The same-recipe hit queues behind the serialized miss, so it waits — but
    # only until the generation deadline, never indefinitely.
    hit = Task.async(fn -> FixtureCatalogue.fetch(cached, server: catalogue) end)

    assert {:error, :generation_timeout} = Task.await(miss, 15_000)
    assert {:ok, "warm"} = Task.await(hit, 15_000)

    # The failed recipe stores nothing and a retry succeeds.
    assert {:ok, "recovered"} =
             FixtureCatalogue.fetch(stuck, server: catalogue, generate: write_once("recovered"))

    assert %{generated: 2} = FixtureCatalogue.stats(catalogue)
  end

  test "a dead requester does not poison the catalogue", %{tmp_dir: root} do
    catalogue = start_catalogue(root)
    test_pid = self()
    recipe = %{family: :fake, marker: :abandoned}
    release = Path.join(root, "release-abandoned")

    generator = fn path ->
      send(test_pid, :abandoned_generation_started)
      wait_for_file(release)
      File.write!(path, "completed")
      :ok
    end

    requester =
      Task.async(fn ->
        FixtureCatalogue.fetch(recipe,
          server: catalogue,
          generate: generator,
          generate_timeout: 30_000
        )
      end)

    assert_receive :abandoned_generation_started
    Task.shutdown(requester, :brutal_kill)

    # The bounded generation still runs to completion and stores its bytes;
    # the reply to the dead caller is dropped harmlessly.
    File.touch!(release)

    assert {:ok, "completed"} =
             FixtureCatalogue.fetch(recipe, server: catalogue, generate: write_once("other"))

    assert %{generated: 1} = FixtureCatalogue.stats(catalogue)
  end

  test "independent instances generate separately into disjoint scratch roots", %{tmp_dir: root} do
    first = start_catalogue(Path.join(root, "a"))
    second = start_catalogue(Path.join(root, "b"))

    %{scratch: first_scratch} = FixtureCatalogue.stats(first)
    %{scratch: second_scratch} = FixtureCatalogue.stats(second)
    assert first_scratch != second_scratch
    assert String.starts_with?(first_scratch, Path.join(root, "a"))
    assert String.starts_with?(second_scratch, Path.join(root, "b"))

    recipe = %{family: :fake, shared: true}
    assert {:ok, "a"} = FixtureCatalogue.fetch(recipe, server: first, generate: write_once("a"))
    assert {:ok, "b"} = FixtureCatalogue.fetch(recipe, server: second, generate: write_once("b"))

    assert_received {:generated, a_path}
    assert_received {:generated, b_path}
    assert String.starts_with?(a_path, first_scratch)
    assert String.starts_with?(b_path, second_scratch)

    assert %{generated: 1, entries: 1} = FixtureCatalogue.stats(first)
    assert %{generated: 1, entries: 1} = FixtureCatalogue.stats(second)

    assert {:ok, "a"} =
             FixtureCatalogue.fetch(recipe, server: first, generate: write_once("stale"))

    assert {:ok, "b"} =
             FixtureCatalogue.fetch(recipe, server: second, generate: write_once("stale"))

    # Stopping one instance removes only its own scratch root.
    GenServer.stop(first)
    refute File.exists?(first_scratch)
    assert File.exists?(second_scratch)

    assert {:ok, "b"} =
             FixtureCatalogue.fetch(recipe, server: second, generate: write_once("stale"))
  end

  test "two instances in the same parent never share a scratch root", %{tmp_dir: root} do
    first = start_catalogue(root)
    second = start_catalogue(root)

    %{scratch: first_scratch} = FixtureCatalogue.stats(first)
    %{scratch: second_scratch} = FixtureCatalogue.stats(second)
    assert first_scratch != second_scratch

    # Stale-looking content inside one instance's root is never mistaken for
    # the other's generation, and one instance's cleanup leaves the other's
    # root alone.
    first_scratch |> Path.join("gen-0.mp3") |> File.write!("not media; stale bytes")

    recipe = %{family: :fake, stale: true}

    assert {:ok, "fresh"} =
             FixtureCatalogue.fetch(recipe, server: second, generate: write_once("fresh"))

    GenServer.stop(first)
    refute File.exists?(first_scratch)
    assert File.dir?(second_scratch)
  end

  test "an existing object is never adopted as the scratch root", %{tmp_dir: root} do
    test_pid = self()

    for object <- [:directory, :file, :symlink] do
      name = "claimed-#{object}"
      path = Path.join(root, name)

      case object do
        :directory -> File.mkdir!(path)
        :file -> File.write!(path, "not a scratch dir")
        :symlink -> root |> Path.join("elsewhere") |> File.ln_s!(path)
      end

      # A refused start returns the error and asynchronously propagates the
      # stop reason through the caller link, so a disposable trapping
      # middleman performs it.
      spawn(fn ->
        Process.flag(:trap_exit, true)

        result =
          FixtureCatalogue.start_link(name: nil, scratch_parent: root, scratch_name: name)

        send(test_pid, {:start_result, object, result})
      end)

      assert_receive {:start_result, ^object, {:error, {:scratch_unavailable, _parent, :eexist}}},
                     5_000

      case object do
        :directory -> assert File.dir?(path)
        :file -> assert File.read!(path) == "not a scratch dir"
        :symlink -> assert File.lstat!(path).type == :symlink
      end
    end
  end

  @tag :peer_vm
  test "a second BEAM with the same parent and suffix gets a different scratch root",
       %{tmp_dir: root} do
    {:ok, peer, _node} = :peer.start_link(%{connection: :standard_io})
    :peer.call(peer, :code, :add_paths, [:code.get_path()])
    {:ok, _apps} = :peer.call(peer, Application, :ensure_all_started, [:elixir])

    # Unlinked start: a :peer.call caller is transient, and its normal exit
    # would shut a trapping linked server down with it.
    {:ok, peer_catalogue} =
      :peer.call(
        peer,
        GenServer,
        :start,
        [FixtureCatalogue, [name: nil, scratch_parent: root], []]
      )

    peer_scratch = :peer.call(peer, FixtureCatalogue, :stats, [peer_catalogue]).scratch

    own = start_catalogue(root)
    %{scratch: own_scratch} = FixtureCatalogue.stats(own)

    assert peer_scratch != own_scratch
    assert String.contains?(peer_scratch, "fixture-catalogue-")
    assert String.contains?(own_scratch, "fixture-catalogue-")

    # Stopping the peer VM kills its catalogue; whatever litter remains can
    # only be its own root, never this VM's.
    assert File.dir?(peer_scratch)
    :peer.stop(peer)
    assert File.dir?(own_scratch)
  end

  test "a halting VM sweeps the owned scratch root through at_exit", %{tmp_dir: root} do
    # at_exit only exists where the Elixir application does, so a real
    # `elixir` VM — not a bare erl peer — proves the graceful-halt path.
    code_path = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    script = """
    {:ok, catalogue} =
      SoundShelf.FixtureCatalogue.start_link(
        name: nil,
        scratch_parent: #{inspect(root)}
      )

    IO.puts(SoundShelf.FixtureCatalogue.stats(catalogue).scratch)
    System.stop()
    """

    {output, 0} = System.cmd("elixir", code_path ++ ["-e", script])
    peer_scratch = String.trim(output)
    assert String.contains?(peer_scratch, "fixture-catalogue-")
    refute File.exists?(peer_scratch)
  end

  test "a linked owner's shutdown exit still removes the owned scratch root", %{tmp_dir: root} do
    test_pid = self()

    owner =
      spawn(fn ->
        {:ok, catalogue} = FixtureCatalogue.start_link(name: nil, scratch_parent: root)
        send(test_pid, {:catalogue, catalogue})

        receive do
          :die -> :ok
        end
      end)

    assert_receive {:catalogue, catalogue}
    %{scratch: scratch} = FixtureCatalogue.stats(catalogue)
    assert File.dir?(scratch)

    ref = Process.monitor(catalogue)
    Process.exit(owner, :shutdown)
    assert_receive {:DOWN, ^ref, :process, ^catalogue, :shutdown}
    refute File.exists?(scratch)
  end

  test "helper recipes cover every output-affecting field" do
    mp3_recipe = MediaFixtures.mono_mp3_recipe("mono.mp3")
    m4a_recipe = MediaFixtures.mono_m4a_recipe("mono.m4a")
    tone_mp3_recipe = MediaFixtures.audio_recipe("mp3", "libmp3lame")
    tone_m4a_recipe = MediaFixtures.audio_recipe("m4a", "aac")
    tone_adts_recipe = MediaFixtures.audio_recipe("aac", "aac")

    recipes = [mp3_recipe, m4a_recipe, tone_mp3_recipe, tone_m4a_recipe, tone_adts_recipe]
    assert length(Enum.uniq(recipes)) == length(recipes)

    for recipe <- recipes do
      assert is_binary(recipe.input)
      assert is_list(recipe.args)
      assert is_binary(recipe.extension)
      assert recipe.chapters == :none
      assert recipe.artwork == :none
    end

    # Codec/encoder and bitrate options live in the resolved arguments.
    assert mp3_recipe.args == ["-c:a", "libmp3lame", "-b:a", "128k"]

    assert m4a_recipe.args == [
             "-c:a",
             "aac",
             "-b:a",
             "128k",
             "-metadata",
             "title=Source Title",
             "-metadata",
             "artist=Source Artist"
           ]

    assert tone_mp3_recipe.args == ["-c:a", "libmp3lame", "-metadata", "title=Test tone"]

    # Waveform, duration and rate live in the resolved input description.
    assert mp3_recipe.input =~ "d=12"
    assert mp3_recipe.input =~ "s=44100"
    assert tone_mp3_recipe.input == "sine=duration=0.3"

    # Caller names only matter through the output suffix they imply.
    assert MediaFixtures.mono_mp3_recipe("book.mp3") == mp3_recipe
    assert MediaFixtures.mono_mp3_recipe("first.mp3") == mp3_recipe
    assert MediaFixtures.mono_mp3_recipe("book.ogg") != mp3_recipe
    assert MediaFixtures.mono_m4a_recipe("book.m4a") == m4a_recipe
  end

  test "every routed helper gives each consumer a private writable 0600 copy", %{tmp_dir: root} do
    producers = [
      &MediaFixtures.mono_mp3/2,
      &MediaFixtures.mono_m4a/2,
      &MediaFixtures.audio(&1, String.trim_leading(Path.extname(&2), "."), "libmp3lame")
    ]

    for {producer, family} <- Enum.zip(producers, ["mono.mp3", "mono.m4a", "tone.mp3"]) do
      first_root = Path.join(root, "first-#{family}")
      second_root = Path.join(root, "second-#{family}")
      File.mkdir!(first_root)
      File.mkdir!(second_root)

      first = producer.(first_root, family)
      second = producer.(second_root, "renamed#{Path.extname(family)}")

      for path <- [first, second] do
        stat = File.stat!(path)
        assert stat.type == :regular
        assert Bitwise.band(stat.mode, 0o777) == 0o600
      end

      # Caller-owned copies are independent files with identical bytes.
      assert File.read!(first) == File.read!(second)
      assert File.stat!(first).inode != File.stat!(second).inode

      # Mutating or deleting one consumer's copy leaves the other usable.
      File.write!(first, "corrupted")
      File.rm_rf!(first_root)
      assert File.stat!(second).type == :regular
      refute File.read!(second) == "corrupted"
    end
  end

  test "concurrent helper calls to distinct destinations each get a private copy",
       %{tmp_dir: root} do
    results =
      1..6
      |> Enum.map(fn index ->
        dir = Path.join(root, "concurrent-#{index}")
        File.mkdir!(dir)

        Task.async(fn -> MediaFixtures.mono_mp3(dir, "call-#{index}.mp3") end)
      end)
      |> Task.await_many(60_000)

    assert results |> Enum.uniq() |> Enum.count_until(7) == 6

    stats = Enum.map(results, &File.stat!/1)
    assert Enum.all?(stats, &(&1.type == :regular))
    assert Enum.all?(stats, &(Bitwise.band(&1.mode, 0o777) == 0o600))
    assert stats |> Enum.uniq_by(& &1.inode) |> Enum.count_until(7) == 6

    payload = results |> hd() |> File.read!()
    assert Enum.all?(results, &(File.read!(&1) == payload))
  end

  test "destination policy: existing objects are kept, stat failures raise", %{tmp_dir: root} do
    # Existing regular file: kept untouched and returned.
    existing = Path.join(root, "mono.mp3")
    File.write!(existing, "sentinel")
    assert MediaFixtures.mono_mp3(root) == existing
    assert File.read!(existing) == "sentinel"

    # Existing directory: kept untouched and returned.
    dir_root = Path.join(root, "dir-root")
    dir_root |> Path.join("mono.mp3") |> File.mkdir_p!()
    dir = Path.join(dir_root, "mono.mp3")
    assert MediaFixtures.mono_mp3(dir_root) == dir
    assert File.dir?(dir)

    # Symlink to a file: kept untouched, never written through.
    link_root = Path.join(root, "link-root")
    File.mkdir!(link_root)
    target = Path.join(link_root, "real.bin")
    File.write!(target, "untouched")
    link = Path.join(link_root, "mono.mp3")
    File.ln_s!(target, link)
    assert MediaFixtures.mono_mp3(link_root) == link
    assert File.lstat!(link).type == :symlink
    assert File.read!(target) == "untouched"

    # Dangling symlink: kept untouched — the deliberate departure from the
    # old helper, which let FFmpeg create the target through the link.
    dangling_root = Path.join(root, "dangling-root")
    File.mkdir!(dangling_root)
    dangling = Path.join(dangling_root, "mono.mp3")
    missing_target = Path.join(dangling_root, "phantom.bin")
    File.ln_s!(missing_target, dangling)
    assert MediaFixtures.mono_mp3(dangling_root) == dangling
    assert File.lstat!(dangling).type == :symlink
    refute File.exists?(missing_target)

    # A destination under a path component that is not a directory cannot
    # pretend to exist: stat errors raise instead of returning success.
    notdir = Path.join(root, "notdir")
    File.write!(notdir, "a file, not a directory")
    assert_raise File.Error, fn -> MediaFixtures.mono_mp3(notdir) end

    # Missing parents are never created and still raise.
    missing = Path.join(root, "missing")
    assert_raise File.Error, fn -> MediaFixtures.mono_mp3(missing) end
    refute File.exists?(missing)
  end

  test "unsupported destinations still fail loudly through generation", %{tmp_dir: root} do
    # An absent destination drives a real FFmpeg invocation, so an
    # uninferrable container or codec errors instead of producing a file.
    assert catch_error(MediaFixtures.audio(root, "unknownzz", "aac"))
    refute root |> Path.join("tone.unknownzz") |> File.exists?()

    assert catch_error(MediaFixtures.audio(root, "mp3", "not_a_codec"))
    refute root |> Path.join("tone.mp3") |> File.exists?()
  end

  test "generated helper files keep their real media contract", %{tmp_dir: root} do
    mp3_path = MediaFixtures.mono_mp3(root)
    assert {:ok, media} = Audio.probe(mp3_path)
    assert media.codec == "mp3"
    assert media.container == "mp3"
    assert media.duration > 10 and media.duration < 14

    assert [%{codec: "mp3", type: "audio", sample_rate: 44_100, channels: 1} | _rest] =
             media.streams

    m4a = MediaFixtures.mono_m4a(root)
    assert {:ok, m4a_media} = Audio.probe(m4a)
    assert m4a_media.codec == "aac"
    assert m4a_media.container == "mov"
    assert m4a_media.duration > 10 and m4a_media.duration < 14
    assert m4a_media.tags["title"] == "Source Title"
    assert m4a_media.tags["artist"] == "Source Artist"
    assert [%{codec: "aac", sample_rate: 44_100, channels: 1} | _rest] = m4a_media.streams

    for {extension, codec, probed} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "aac"}] do
      tone = MediaFixtures.audio(root, extension, codec)
      assert {:ok, tone_media} = Audio.probe(tone)
      assert tone_media.codec == probed
      assert tone_media.duration > 0.1 and tone_media.duration < 1
      assert tone_media.tags["title"] == "Test tone"
    end
  end

  test "repeated helper requests in different roots return matching bytes", %{tmp_dir: root} do
    first_root = Path.join(root, "one")
    second_root = Path.join(root, "two")
    File.mkdir!(first_root)
    File.mkdir!(second_root)

    first = MediaFixtures.mono_mp3(first_root)
    second = MediaFixtures.mono_mp3(second_root, "book.mp3")
    third = MediaFixtures.audio(second_root, "mp3", "libmp3lame")

    assert File.read!(first) == File.read!(second)
    assert File.stat!(first).inode != File.stat!(second).inode
    assert File.read!(first) != File.read!(third)
  end
end
