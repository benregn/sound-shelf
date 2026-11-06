defmodule SoundShelf.FixtureCatalogueTest do
  @moduledoc """
  Isolation, identity and failure coverage for the generated-input catalogue.

  Most tests use deterministic injected generators on anonymous instances, so
  they do not run FFmpeg or touch the suite-wide catalogue. The real-media
  contract checks at the end exercise the actual helper recipes.
  """

  use ExUnit.Case, async: true

  alias SoundShelf.Audio
  alias SoundShelf.FixtureCatalogue
  alias SoundShelf.MediaFixtures

  @moduletag :tmp_dir

  defp start_catalogue(root) do
    {:ok, catalogue} = FixtureCatalogue.start_link(name: nil, scratch_parent: root)
    catalogue
  end

  defp write_once(contents) do
    test_pid = self()

    fn path ->
      send(test_pid, {:generated, path})
      File.write!(path, contents)
      :ok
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

    generator = fn path ->
      send(test_pid, :generation_started)

      receive do
        :release -> :ok
      after
        10_000 -> raise "barrier was never released"
      end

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

    send(catalogue, :release)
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

  test "consumer copies are private writable files that cannot disturb the catalogue or each other",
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
    %{scratch: _scratch} = FixtureCatalogue.stats(catalogue)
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
    first_root = Path.join(root, "first")
    second_root = Path.join(root, "second")
    File.mkdir!(first_root)
    File.mkdir!(second_root)

    first = MediaFixtures.mono_mp3(first_root)
    second = MediaFixtures.mono_mp3(second_root, "book.mp3")

    for path <- [first, second] do
      stat = File.stat!(path)
      assert stat.type == :regular
      assert Bitwise.band(stat.mode, 0o777) == 0o600
    end

    # An existing destination is kept untouched and returned, the way the
    # FFmpeg refusal always left it — no overwrite, no error.
    assert MediaFixtures.mono_mp3(first_root) == first
    File.write!(first, "corrupted")
    assert MediaFixtures.mono_mp3(first_root) == first
    assert File.read!(first) == "corrupted"

    sentinel = Path.join(first_root, "sentinel.bin")
    File.write!(sentinel, "untouched")
    link = Path.join(first_root, "linked.mp3")
    File.ln_s!(sentinel, link)
    assert MediaFixtures.mono_mp3(first_root, "linked.mp3") == link
    assert File.lstat!(link).type == :symlink
    assert File.read!(sentinel) == "untouched"

    # Parent directories are never auto-created.
    missing = Path.join(root, "missing")
    assert catch_error(MediaFixtures.mono_mp3(missing))
    refute File.exists?(missing)

    # Deleting the first consumer's tree leaves the second copy usable.
    File.rm_rf!(first_root)
    assert {:ok, media} = Audio.probe(second)
    assert media.codec == "mp3"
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
