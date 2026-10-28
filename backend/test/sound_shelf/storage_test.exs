defmodule SoundShelf.StorageTest do
  use ExUnit.Case, async: true

  alias SoundShelf.Media.Probe
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  @moduletag :tmp_dir

  test "stages MP3 and M4A under generated identities and resolves after input removal", %{
    tmp_dir: root
  } do
    input_root = Path.join(root, "input")
    storage_root = Path.join(root, "storage")
    File.mkdir!(input_root)

    for {extension, encoder, codec} <- [{"mp3", "libmp3lame", "mp3"}, {"m4a", "aac", "aac"}] do
      fixture_root = Path.join(input_root, extension)
      File.mkdir!(fixture_root)
      original = MediaFixtures.audio(fixture_root, extension, encoder)
      upload = Path.join(input_root, "extensionless-#{extension}")
      File.cp!(original, upload)

      task =
        Task.async(fn ->
          Storage.stage_upload(
            %{path: upload, filename: "submitted.#{String.upcase(extension)}"},
            %{author: "A. Writer", title: "The Long Book"},
            root: storage_root,
            max_upload_bytes: 1_000_000
          )
        end)

      assert {:ok, reference} = Task.await(task)
      File.rm!(upload)

      assert reference.audiobook_id =~ ~r/^[0-9a-f-]{36}$/
      assert String.starts_with?(reference.storage_directory, "A. Writer/The Long Book")
      assert reference.upload_path == "#{reference.storage_directory}/.upload.#{extension}"
      refute Path.type(reference.storage_directory) == :absolute

      assert {:ok, resolved} = Storage.resolve_upload(reference, root: storage_root)
      assert File.stat!(resolved).mode |> Bitwise.band(0o077) == 0

      assert File.stat!(Path.join(Path.dirname(resolved), ".sound-shelf-owner")).mode
             |> Bitwise.band(0o077) == 0

      assert {:ok, media} = Probe.probe(resolved)
      assert media.codec == codec
      assert {:ok, ^resolved} = Storage.resolve_upload(reference, root: storage_root)
    end
  end

  test "rejects a WAV-wrapped MP3 upload and cleans only its owned attempt", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    wrapped = MediaFixtures.wav_wrapped_mp3(root)
    sibling_input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, sibling} =
             Storage.stage_upload(
               %{path: sibling_input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    sibling_source = Path.join(storage_root, sibling.upload_path)
    sibling_bytes = File.read!(sibling_source)
    sibling_sentinel = Path.join(Path.dirname(sibling_source), "sibling-sentinel")
    outside_sentinel = Path.join(root, "outside-sentinel")
    File.write!(sibling_sentinel, "preserve sibling")
    File.write!(outside_sentinel, "preserve outside")

    assert {:error, :staging_failed} =
             Storage.stage_upload(
               %{path: wrapped, filename: "wrapped.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert File.ls!(Path.join(storage_root, "Author")) == ["Book"]
    assert File.read!(sibling_source) == sibling_bytes
    assert File.read!(sibling_sentinel) == "preserve sibling"
    assert File.read!(outside_sentinel) == "preserve outside"
    assert {:ok, ^sibling_source} = Storage.resolve_upload(sibling, root: storage_root)
  end

  test "a completed staging call has exited before the owned source is reused", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    parent = self()

    caller =
      spawn(fn ->
        result =
          Storage.stage_upload(
            %{path: input, filename: "book.mp3"},
            %{author: "Author", title: "Book"},
            root: storage_root,
            max_upload_bytes: 1_000_000
          )

        send(parent, {:staged, result})
      end)

    assert_receive {:staged, {:ok, reference}}, 10_000
    ref = Process.monitor(caller)
    assert_receive {:DOWN, ^ref, :process, ^caller, reason}
    assert reason in [:normal, :noproc]
    File.rm!(input)
    assert {:ok, path} = Storage.resolve_upload(reference, root: storage_root)
    assert {:ok, %{codec: "mp3"}} = Probe.probe(path)
  end

  test "enforces the byte cap during streaming and accepts exact-cap input", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = Path.join(root, "input.mp3")
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    File.cp!(fixture, input)
    size = File.stat!(input).size
    upload = %{path: input, filename: "input.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:error, _} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: size - 1
             )

    assert {:ok, exact_reference} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: size
             )

    assert {:ok, below_reference} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: size + 1
             )

    assert {:ok, path} = Storage.resolve_upload(exact_reference, root: storage_root)
    assert File.stat!(path).size == size
    assert {:ok, _} = Storage.resolve_upload(below_reference, root: storage_root)

    assert {:error, :invalid_limit} =
             Storage.stage_upload(upload, metadata, root: storage_root, max_upload_bytes: 0)
  end

  test "rejects unsupported and malformed submitted filenames without creating reservations", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    for filename <- ["book.wav", "../book.mp3", "nested/book.mp3", "bad\0name.mp3", ""] do
      assert {:error, _} =
               Storage.stage_upload(
                 %{path: input, filename: filename},
                 %{author: "Author", title: "Book"},
                 root: storage_root,
                 max_upload_bytes: 1_000_000
               )
    end

    refute File.exists?(storage_root)
  end

  test "sanitizes metadata into readable single components and never adopts collisions", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}

    assert {:ok, first} =
             Storage.stage_upload(upload, %{author: "../A/ Writer", title: "../Book"}, options)

    assert {:ok, second} =
             Storage.stage_upload(upload, %{author: "../A/ Writer", title: "../Book"}, options)

    refute first.audiobook_id == second.audiobook_id
    refute first.storage_directory == second.storage_directory
    assert {:ok, _} = Storage.resolve_upload(first, root: storage_root)
    assert {:ok, _} = Storage.resolve_upload(second, root: storage_root)
  end

  test "a probe failure removes only its owned reservation", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    executable = Path.join(root, "failed-probe")
    File.write!(executable, "#!/bin/sh\nexit 1\n")
    File.chmod!(executable, 0o700)
    storage_root = Path.join(root, "storage")

    assert {:error, :staging_failed} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000,
               probe: [executable: executable]
             )

    assert File.ls!(Path.join(storage_root, "Author")) == []
  end

  test "failed cleanup retains ownership evidence when unexpected files appear", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    executable = Path.join(root, "probe-with-leftover")

    File.write!(
      executable,
      "#!/bin/sh\nfor arg do last=$arg; done\ntouch \"$(dirname \"$last\")/unexpected\"\nexit 1\n"
    )

    File.chmod!(executable, 0o700)
    storage_root = Path.join(root, "storage")

    assert {:error, :staging_failed} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000,
               probe: [executable: executable]
             )

    book = Path.join(storage_root, "Author/Book")
    assert File.regular?(Path.join(book, ".sound-shelf-owner"))
    assert File.regular?(Path.join(book, "unexpected"))
    refute File.exists?(Path.join(book, ".upload.mp3"))
  end

  test "simultaneous reservations for identical labels receive separate owned directories", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    results =
      1..2
      |> Task.async_stream(
        fn _ ->
          Storage.stage_upload(
            %{path: input, filename: "book.mp3"},
            %{author: "Author", title: "Book"},
            root: storage_root,
            max_upload_bytes: 1_000_000
          )
        end,
        max_concurrency: 2,
        timeout: 15_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert [{:ok, first}, {:ok, second}] = results
    refute first.audiobook_id == second.audiobook_id
    refute first.storage_directory == second.storage_directory
    assert {:ok, _} = Storage.resolve_upload(first, root: storage_root)
    assert {:ok, _} = Storage.resolve_upload(second, root: storage_root)
  end

  test "rejects a symlink storage root without touching its target", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    target = Path.join(root, "outside")
    storage_root = Path.join(root, "storage-link")
    File.mkdir!(target)
    sentinel = Path.join(target, "sentinel")
    File.write!(sentinel, "untouched")
    :ok = File.ln_s(target, storage_root)

    assert {:error, :unsafe_storage_root} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert File.read!(sentinel) == "untouched"
  end

  test "rejects symlink input and refuses source or book symlink replacements", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    input_link = Path.join(root, "input-link.mp3")
    :ok = File.ln_s(input, input_link)
    storage_root = Path.join(root, "storage")

    assert {:error, :invalid_upload} =
             Storage.stage_upload(
               %{path: input_link, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    source = Path.join(storage_root, reference.upload_path)
    saved = source <> ".saved"
    File.rename!(source, saved)
    :ok = File.ln_s(input, source)
    assert {:error, :invalid_reference} = Storage.resolve_upload(reference, root: storage_root)
    File.rm!(source)
    File.rename!(saved, source)
  end

  test "forged, traversing, wrong-owner, and marker-replaced references are refused", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    options = [root: storage_root, max_upload_bytes: 1_000_000]

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               options
             )

    assert {:error, _} =
             Storage.resolve_upload(%{reference | upload_path: "../outside"}, root: storage_root)

    assert {:error, _} =
             Storage.resolve_upload(
               %{reference | audiobook_id: "00000000-0000-7000-8000-000000000000"},
               root: storage_root
             )

    marker =
      Path.join(storage_root, reference.storage_directory) |> Path.join(".sound-shelf-owner")

    File.rm!(marker)
    File.write!(marker, "not the owner")
    assert {:error, _} = Storage.resolve_upload(reference, root: storage_root)
  end

  test "discard removes only its owned reservation and leaves sibling books intact", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:ok, first} = Storage.stage_upload(upload, metadata, options)
    assert {:ok, second} = Storage.stage_upload(upload, metadata, options)
    {:ok, sibling_path} = Storage.resolve_upload(second, root: storage_root)
    sibling_bytes = File.read!(sibling_path)

    assert :ok = Storage.discard_upload(first, root: storage_root)
    assert {:error, _} = Storage.resolve_upload(first, root: storage_root)
    assert {:ok, ^sibling_path} = Storage.resolve_upload(second, root: storage_root)
    assert File.read!(sibling_path) == sibling_bytes
  end
end
