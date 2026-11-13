defmodule SoundShelf.StorageTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias SoundShelf.Audio
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Cover
  alias SoundShelf.Storage.Master
  alias SoundShelf.Storage.Source
  alias SoundShelf.Storage.SourceAttempt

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

      assert String.starts_with?(
               reference.source_path,
               reference.storage_directory <> "/.source-"
             )

      assert String.ends_with?(reference.source_path, "/source." <> extension)

      assert reference.source_path |> Path.dirname() |> Path.basename() =~
               ~r/^\.source-[0-9a-f-]{36}$/

      refute Path.type(reference.storage_directory) == :absolute

      assert {:ok, resolved} = Storage.resolve_source(reference, root: storage_root)
      assert File.stat!(resolved).mode |> Bitwise.band(0o077) == 0

      marker = resolved |> Path.dirname() |> Path.dirname() |> Path.join(".sound-shelf-owner")
      assert File.stat!(marker).mode |> Bitwise.band(0o077) == 0

      assert {:ok, media} = Audio.probe(resolved)
      assert media.codec == codec
      assert {:ok, ^resolved} = Storage.resolve_source(reference, root: storage_root)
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

    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)
    sibling_sentinel = sibling_source |> Path.dirname() |> Path.join("sibling-sentinel")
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

    assert storage_root |> Path.join("Author") |> File.ls!() == ["Book"]
    assert File.read!(sibling_source) == sibling_bytes
    assert File.read!(sibling_sentinel) == "preserve sibling"
    assert File.read!(outside_sentinel) == "preserve outside"
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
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
    assert {:ok, path} = Storage.resolve_source(reference, root: storage_root)
    assert {:ok, %{codec: "mp3"}} = Audio.probe(path)
  end

  test "enforces the byte cap during streaming and accepts exact-cap input", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = Path.join(root, "input.mp3")
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    File.cp!(fixture, input)
    size = File.stat!(input).size
    upload = %{path: input, filename: "input.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:error, :upload_too_large} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: size - 1
             )

    refute storage_root |> Path.join("Author/Book") |> File.exists?()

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

    assert {:ok, path} = Storage.resolve_source(exact_reference, root: storage_root)
    assert File.stat!(path).size == size
    assert {:ok, _path} = Storage.resolve_source(below_reference, root: storage_root)

    assert {:error, :invalid_limit} =
             Storage.stage_upload(upload, metadata, root: storage_root, max_upload_bytes: 0)
  end

  test "rejects an empty upload with its exact validation error", %{tmp_dir: root} do
    input = Path.join(root, "empty.mp3")
    File.write!(input, <<>>)
    storage_root = Path.join(root, "storage")

    assert {:error, :empty_upload} =
             Storage.stage_upload(
               %{path: input, filename: "empty.mp3"},
               %{author: "Author", title: "Empty"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    refute storage_root |> Path.join("Author/Empty") |> File.exists?()
    assert storage_root |> Path.join("Author") |> File.ls!() == []
  end

  test "copy I/O and close failures return safe errors after closing both handles", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    parent = self()

    failures = [
      {:read, [copy_read_fun: fn _source, _bytes -> {:error, :eio} end], :copy_failed},
      {:write, [copy_write_fun: fn _target, _bytes -> {:error, :eio} end], :copy_failed},
      {:sync, [copy_sync_fun: fn _target -> {:error, :eio} end], :sync_failed},
      {:source_close, [], :copy_failed},
      {:target_close, [], :copy_failed}
    ]

    for {failure, injected_io, expected_error} <- failures do
      storage_root = Path.join(root, "storage-#{failure}")

      options =
        [
          root: storage_root,
          max_upload_bytes: 1_000_000,
          copy_source_close_fun: recording_close(parent, :source, failure == :source_close),
          copy_target_close_fun: recording_close(parent, :target, failure == :target_close)
        ] ++ injected_io

      assert {:error, ^expected_error} =
               Storage.stage_upload(
                 %{path: input, filename: "book.mp3"},
                 %{author: "Author", title: "Book"},
                 options
               )

      assert_receive {:storage_handle_closed, :target, :ok}
      assert_receive {:storage_handle_closed, :source, :ok}
      refute storage_root |> Path.join("Author/Book") |> File.exists?()
      assert storage_root |> Path.join("Author") |> File.ls!() == []
    end
  end

  test "validation failure wins over close and cleanup failures without deleting siblings", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:ok, sibling} = Storage.stage_upload(upload, metadata, options)
    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)
    sibling_sentinel = sibling_source |> Path.dirname() |> Path.join("sibling-sentinel")
    outside_sentinel = Path.join(root, "outside-sentinel")
    File.write!(sibling_sentinel, "preserve sibling")
    File.write!(outside_sentinel, "preserve outside")

    failed_book = Path.join(storage_root, "Author/Book (1)")
    unexpected = Path.join(failed_book, "unexpected")
    parent = self()
    size = File.stat!(input).size

    log =
      capture_log(fn ->
        assert {:error, :upload_too_large} =
                 Storage.stage_upload(upload, metadata,
                   root: storage_root,
                   max_upload_bytes: size - 1,
                   copy_read_fun: fn source, bytes ->
                     File.write!(unexpected, "preserve unowned file")
                     IO.binread(source, bytes)
                   end,
                   copy_source_close_fun: recording_close(parent, :source, true),
                   copy_target_close_fun: recording_close(parent, :target, false)
                 )
      end)

    assert_receive {:storage_handle_closed, :target, :ok}
    assert_receive {:storage_handle_closed, :source, :ok}
    assert log =~ "upload_staging_cleanup_failed"
    assert log =~ "reason=upload_too_large"
    refute log =~ "eio"
    assert File.read!(unexpected) == "preserve unowned file"
    assert failed_book |> Path.join(".sound-shelf-owner") |> File.regular?()
    refute failed_book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
    assert File.read!(sibling_source) == sibling_bytes
    assert File.read!(sibling_sentinel) == "preserve sibling"
    assert File.read!(outside_sentinel) == "preserve outside"
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
  end

  test "rejects unsupported and malformed submitted filenames without creating reservations", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    for filename <- ["book.wav", "../book.mp3", "nested/book.mp3", "bad\0name.mp3", ""] do
      assert {:error, _reason} =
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
    assert {:ok, _first_path} = Storage.resolve_source(first, root: storage_root)
    assert {:ok, _second_path} = Storage.resolve_source(second, root: storage_root)
  end

  test "refuses malformed, reserved and nonbinary metadata labels", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    for metadata <- [
          %{author: <<0xFF, 0xFE>>, title: "Book"},
          %{author: "Author", title: <<0x80>>},
          %{author: "Author", title: <<0x61, 0xC0, 0x80>>},
          %{author: "Author", title: <<0xE2, 0x82>>},
          %{author: 1, title: "Book"},
          %{author: "Author", title: nil},
          %{author: ~c"Author", title: "Book"},
          %{author: ".", title: "Book"},
          %{author: "..", title: "Book"},
          %{author: "...", title: "Book"},
          %{author: " . ", title: "Book"},
          %{author: "", title: "Book"},
          %{author: "   ", title: "Book"},
          %{author: ". . .", title: "Book"},
          %{author: "Author", title: ". ."}
        ] do
      assert {:error, :invalid_metadata_labels} =
               Storage.reserve_audiobook(metadata, root: storage_root),
             "expected refusal for #{inspect(metadata)}"
    end

    refute File.exists?(storage_root)
  end

  test "normalizes separators, control bytes and combining marks into NFC components", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    assert {:ok, spaced} =
             Storage.reserve_audiobook(
               %{author: "A/B\\C", title: "D\x00E\x1FF\x7FG\nH\tI"},
               root: storage_root
             )

    assert spaced.storage_directory == "A B C/D E F G H I"

    assert {:ok, composed} =
             Storage.reserve_audiobook(
               %{author: "Ło" <> <<0xCC, 0x88>> <> "w", title: "e" <> <<0xCC, 0x81>> <> "l"},
               root: storage_root
             )

    assert composed.storage_directory == "Łöw/él"

    assert {:ok, stripped} =
             Storage.reserve_audiobook(
               %{author: "..Author", title: ".sound-shelf-owner"},
               root: storage_root
             )

    assert stripped.storage_directory == "Author/sound-shelf-owner"
    refute Path.basename(stripped.storage_directory) == ".sound-shelf-owner"
  end

  test "strips interleaved dot and whitespace prefixes from components", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    for label <- [
          ". ..Author",
          ". . \x00.sound-shelf-owner",
          ".//\\. .◌́/ ł/. \x00\x00aa.",
          ".. \t.Book"
        ] do
      assert {:ok, reservation} =
               Storage.reserve_audiobook(%{author: "A", title: label}, root: storage_root),
             "expected reservation for #{inspect(label)}"

      for component <- Path.split(reservation.storage_directory) do
        refute String.starts_with?(component, "."),
               "leading dot survived in #{inspect(component)} from #{inspect(label)}"
      end
    end
  end

  test "clips long labels at grapheme boundaries within the component byte limit", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    assert {:ok, clipped} =
             Storage.reserve_audiobook(
               %{author: String.duplicate("ł", 200), title: "Book"},
               root: storage_root
             )

    [author_component | _rest] = Path.split(clipped.storage_directory)
    assert author_component == String.duplicate("ł", 90)
    assert String.valid?(author_component)

    assert {:ok, decomposed} =
             Storage.reserve_audiobook(
               %{author: "Book", title: String.duplicate("a" <> <<0xCC, 0x81>>, 200)},
               root: storage_root
             )

    [_author, title_component] = Path.split(decomposed.storage_directory)
    assert title_component == String.duplicate("á", 90)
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

    assert storage_root |> Path.join("Author") |> File.ls!() == []
  end

  test "failed cleanup retains ownership evidence when unexpected files appear", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    executable = Path.join(root, "probe-with-leftover")

    File.write!(
      executable,
      ~s|#!/bin/sh\nfor arg do last=$arg; done\ntouch "$(dirname "$last")/unexpected"\nexit 1\n|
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
    assert book |> Path.join(".sound-shelf-owner") |> File.regular?()

    assert [source_directory] =
             book |> File.ls!() |> Enum.filter(&String.starts_with?(&1, ".source-"))

    assert book |> Path.join(source_directory) |> Path.join("unexpected") |> File.regular?()
    refute book |> Path.join(source_directory) |> Path.join("source.mp3") |> File.exists?()
  end

  test "simultaneous reservations for identical labels receive separate owned directories", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    results =
      1..2
      |> Task.async_stream(
        fn _index ->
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
    assert {:ok, _first_path} = Storage.resolve_source(first, root: storage_root)
    assert {:ok, _second_path} = Storage.resolve_source(second, root: storage_root)
  end

  test "rejects unrelated input ancestry before copying or creating storage", %{tmp_dir: root} do
    input_parent = Path.join(root, "input-parent")
    File.mkdir!(input_parent)
    File.chmod!(input_parent, 0o755)
    input = MediaFixtures.audio(input_parent, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")
    current_uid = File.stat!(input_parent).uid
    unrelated_uid = if current_uid == 0, do: 12_345, else: current_uid + 1
    stat_fun = stat_overrides(%{input_parent => %{uid: unrelated_uid, mode: 0o755}})

    assert {:error, :invalid_upload} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000,
               stat_fun: stat_fun
             )

    refute File.exists?(storage_root)
  end

  test "rejects unrelated writable ancestry before copying or creating storage", %{
    tmp_dir: root
  } do
    input_root = Path.join(root, "input")
    File.mkdir!(input_root)
    input = MediaFixtures.audio(input_root, "mp3", "libmp3lame")
    storage_parent = Path.join(root, "storage-parent")
    File.mkdir!(storage_parent)
    File.chmod!(storage_parent, 0o755)
    storage_root = Path.join(storage_parent, "storage")
    current_uid = File.stat!(storage_parent).uid
    unrelated_uid = if current_uid == 0, do: 12_345, else: current_uid + 1

    for mode <- [0o755, 0o1755] do
      stat_fun = stat_overrides(%{storage_parent => %{uid: unrelated_uid, mode: mode}})

      assert {:error, :staging_failed} =
               Storage.stage_upload(
                 %{path: input, filename: "book.mp3"},
                 %{author: "Author", title: "Book"},
                 root: storage_root,
                 max_upload_bytes: 1_000_000,
                 stat_fun: stat_fun
               )

      refute File.exists?(storage_root)
    end
  end

  test "rejects unrelated ancestry during resolution and cleanup without deleting the source", %{
    tmp_dir: root
  } do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_parent = Path.join(root, "storage-parent")
    File.mkdir!(storage_parent)
    File.chmod!(storage_parent, 0o755)
    storage_root = Path.join(storage_parent, "storage")
    current_uid = File.stat!(storage_parent).uid
    unrelated_uid = if current_uid == 0, do: 12_345, else: current_uid + 1

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    source = Path.join(storage_root, reference.source_path)
    stat_fun = stat_overrides(%{storage_parent => %{uid: unrelated_uid, mode: 0o755}})
    options = [root: storage_root, stat_fun: stat_fun]

    assert {:error, :invalid_reference} = Storage.resolve_source(reference, options)

    assert {:error, _reason} =
             Storage.discard_source_attempt(reference, :mp3, options)

    assert File.regular?(source)
  end

  test "allows application-owned, root-owned, and root-owned sticky ancestry", %{tmp_dir: root} do
    current_uid = File.stat!(root).uid
    current_ancestor = Path.join(root, "current-ancestor")
    root_ancestor = Path.join(root, "root-ancestor")
    sticky_ancestor = Path.join(root, "sticky-ancestor")

    for ancestor <- [current_ancestor, root_ancestor, sticky_ancestor] do
      File.mkdir!(ancestor)
      File.chmod!(ancestor, if(ancestor == sticky_ancestor, do: 0o1777, else: 0o755))
    end

    for {ancestor, uid, mode} <- [
          {current_ancestor, current_uid, 0o755},
          {root_ancestor, 0, 0o755},
          {sticky_ancestor, 0, 0o1777}
        ] do
      input = MediaFixtures.audio(ancestor, "mp3", "libmp3lame")
      storage_root = Path.join(ancestor, "storage")
      stat_fun = stat_overrides(%{ancestor => %{uid: uid, mode: mode}})

      assert {:ok, reference} =
               Storage.stage_upload(
                 %{path: input, filename: "book.mp3"},
                 %{author: "Author", title: "Book"},
                 root: storage_root,
                 max_upload_bytes: 1_000_000,
                 stat_fun: stat_fun
               )

      assert {:ok, _path} =
               Storage.resolve_source(reference, root: storage_root, stat_fun: stat_fun)

      assert :ok =
               Storage.discard_source_attempt(reference, :mp3,
                 root: storage_root,
                 stat_fun: stat_fun
               )

      assert :ok = Storage.discard_reservation(reference, root: storage_root, stat_fun: stat_fun)
    end
  end

  test "root ownership is never accepted for private storage leaves", %{tmp_dir: root} do
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    book_path = Path.join(storage_root, reference.storage_directory)
    marker = Path.join(book_path, ".sound-shelf-owner")
    source = Path.join(storage_root, reference.source_path)
    current_uid = File.stat!(root).uid
    unrelated_uid = if current_uid == 0, do: 12_345, else: 0

    for leaf <- [storage_root, book_path, marker, source] do
      mode = File.lstat!(leaf).mode
      stat_fun = stat_overrides(%{leaf => %{uid: unrelated_uid, mode: mode}})

      assert {:error, :invalid_reference} =
               Storage.resolve_source(reference, root: storage_root, stat_fun: stat_fun)
    end

    assert File.regular?(source)
  end

  test "the memoized application UID keeps foreign leaf checks live", %{tmp_dir: root} do
    :persistent_term.erase({Storage, :application_uid})
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    storage_root = Path.join(root, "storage")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert :persistent_term.get({Storage, :application_uid}) == File.stat!(root).uid

    source = Path.join(storage_root, reference.source_path)
    current_uid = File.stat!(source).uid
    unrelated_uid = if current_uid == 0, do: 12_345, else: current_uid + 1
    stat_fun = stat_overrides(%{source => %{uid: unrelated_uid, mode: File.lstat!(source).mode}})

    assert {:error, :invalid_reference} =
             Storage.resolve_source(reference, root: storage_root, stat_fun: stat_fun)

    assert {:ok, ^source} = Storage.resolve_source(reference, root: storage_root)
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

    source = Path.join(storage_root, reference.source_path)
    saved = source <> ".saved"
    File.rename!(source, saved)
    :ok = File.ln_s(input, source)
    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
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

    assert {:error, _reason} =
             Storage.resolve_source(%{reference | source_path: "../outside"}, root: storage_root)

    assert {:error, _reason} =
             Storage.resolve_source(
               %{reference | audiobook_id: "00000000-0000-7000-8000-000000000000"},
               root: storage_root
             )

    marker = Path.join([storage_root, reference.storage_directory, ".sound-shelf-owner"])

    File.rm!(marker)
    File.write!(marker, "not the owner")
    assert {:error, _reason} = Storage.resolve_source(reference, root: storage_root)
  end

  test "reserves owned book directories before a source format is known", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    metadata = %{author: "A. Writer", title: "The Long Book"}

    assert {:ok, first} = Storage.reserve_audiobook(metadata, root: storage_root)
    assert {:ok, second} = Storage.reserve_audiobook(metadata, root: storage_root)

    assert first |> Map.keys() |> Enum.sort() == [:audiobook_id, :storage_directory]
    assert first.audiobook_id =~ ~r/^[0-9a-f-]{36}$/
    refute first.audiobook_id == second.audiobook_id
    refute first.storage_directory == second.storage_directory
    assert first.storage_directory == "A. Writer/The Long Book"
    assert second.storage_directory == "A. Writer/The Long Book (1)"

    for reservation <- [first, second] do
      book_path = Path.join(storage_root, reservation.storage_directory)
      marker_path = Path.join(book_path, ".sound-shelf-owner")
      assert File.stat!(book_path).mode |> Bitwise.band(0o777) == 0o700
      assert File.stat!(marker_path).mode |> Bitwise.band(0o777) == 0o600

      assert marker_path |> File.read!() |> Jason.decode!() == %{
               "version" => 2,
               "audiobook_id" => reservation.audiobook_id,
               "storage_directory" => reservation.storage_directory
             }
    end
  end

  test "truncates long reservation titles on grapheme boundaries, keeping suffix room", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    options = [root: storage_root]

    assert {:ok, accented} =
             Storage.reserve_audiobook(
               %{author: "Author", title: String.duplicate("é", 100)},
               options
             )

    assert accented.storage_directory == "Author/" <> String.duplicate("é", 90)
    assert String.valid?(accented.storage_directory)
    assert byte_size(Path.basename(accented.storage_directory)) == 180

    assert {:ok, suffixed} =
             Storage.reserve_audiobook(
               %{author: "Author", title: String.duplicate("é", 100)},
               options
             )

    assert suffixed.storage_directory ==
             "Author/" <> String.duplicate("é", 88) <> " (1)"

    assert String.valid?(suffixed.storage_directory)

    assert {:ok, boundary} =
             Storage.reserve_audiobook(
               %{author: "Author", title: String.duplicate("a", 179) <> "é"},
               options
             )

    assert boundary.storage_directory == "Author/" <> String.duplicate("a", 179)
    assert String.valid?(boundary.storage_directory)
    assert byte_size(Path.basename(boundary.storage_directory)) == 179

    assert {:ok, cluster} =
             Storage.reserve_audiobook(
               %{author: "Author", title: String.duplicate("b", 179) <> "q̇z"},
               options
             )

    assert cluster.storage_directory == "Author/" <> String.duplicate("b", 179)
    assert String.valid?(cluster.storage_directory)
  end

  test "discards only an owned empty reservation", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    metadata = %{author: "Author", title: "Book"}
    assert {:ok, reservation} = Storage.reserve_audiobook(metadata, root: storage_root)
    assert {:ok, sibling} = Storage.reserve_audiobook(metadata, root: storage_root)

    sibling_marker =
      Path.join([storage_root, sibling.storage_directory, ".sound-shelf-owner"])

    sibling_bytes = File.read!(sibling_marker)

    assert :ok = Storage.discard_reservation(reservation, root: storage_root)
    refute storage_root |> Path.join(reservation.storage_directory) |> File.exists?()
    assert File.read!(sibling_marker) == sibling_bytes
  end

  test "reservation discard refuses contents and version-1 markers without deleting them", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    for contents <- [
          ".source-01234567-89ab-7def-8012-3456789abcdef/source.mp3",
          ".attempt-01234567-89ab-7def-8012-3456789abcdef/candidate.mp3",
          "unexpected",
          "nested/keep"
        ] do
      assert {:ok, reservation} =
               Storage.reserve_audiobook(
                 %{author: "Author", title: "Book #{contents}"},
                 root: storage_root
               )

      book_path = Path.join(storage_root, reservation.storage_directory)
      marker_path = Path.join(book_path, ".sound-shelf-owner")
      marker_bytes = File.read!(marker_path)
      content_path = Path.join(book_path, contents)
      content_path |> Path.dirname() |> File.mkdir_p!()
      File.write!(content_path, "preserve contents")

      assert {:error, :not_owned} =
               Storage.discard_reservation(reservation, root: storage_root)

      assert File.read!(content_path) == "preserve contents"
      assert File.read!(marker_path) == marker_bytes
    end

    assert {:ok, legacy} =
             Storage.reserve_audiobook(%{author: "Author", title: "Legacy"}, root: storage_root)

    legacy_book = Path.join(storage_root, legacy.storage_directory)
    legacy_marker = Path.join(legacy_book, ".sound-shelf-owner")

    legacy_contents =
      Jason.encode!(%{
        version: 1,
        audiobook_id: legacy.audiobook_id,
        storage_directory: legacy.storage_directory,
        upload_path: legacy.storage_directory <> "/.upload.mp3"
      })

    File.write!(legacy_marker, legacy_contents)

    assert {:error, :not_owned} = Storage.discard_reservation(legacy, root: storage_root)
    assert File.read!(legacy_marker) == legacy_contents
  end

  test "finishes and resolves producer-independent MP3 and M4A source attempts", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    for {format, extension, encoder, codec} <- [
          {:mp3, "mp3", "libmp3lame", "mp3"},
          {:m4a, "m4a", "aac", "aac"}
        ] do
      input = MediaFixtures.audio(root, extension, encoder)
      input_bytes = File.read!(input)

      assert {:ok, reservation} =
               Storage.reserve_audiobook(
                 %{author: "Author", title: "Local #{extension}"},
                 root: storage_root
               )

      assert {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
      assert attempt.audiobook_id == reservation.audiobook_id
      assert attempt.storage_directory == reservation.storage_directory
      assert Path.dirname(attempt.source_directory) == reservation.storage_directory
      assert Path.basename(attempt.source_directory) =~ ~r/^\.source-[0-9a-f-]{36}$/
      assert Path.type(attempt.source_directory) == :relative
      assert Path.type(attempt.absolute_directory) == :absolute
      assert attempt.absolute_directory == Path.join(storage_root, attempt.source_directory)
      assert File.stat!(attempt.absolute_directory).mode |> Bitwise.band(0o777) == 0o700
      refute attempt.absolute_directory |> Path.join("source.#{extension}") |> File.exists?()

      output = Path.join(attempt.absolute_directory, "source.#{extension}")
      File.cp!(input, output)

      assert {:ok, %Storage.Source{} = reference} =
               Storage.finish_source_attempt(attempt, format, root: storage_root)

      assert reference.audiobook_id == reservation.audiobook_id
      assert reference.storage_directory == reservation.storage_directory
      assert reference.source_path == attempt.source_directory <> "/source.#{extension}"
      refute inspect(reference) =~ storage_root
      assert File.stat!(output).mode |> Bitwise.band(0o777) == 0o600
      assert File.read!(output) == input_bytes
      assert {:ok, ^output} = Storage.resolve_source(reference, root: storage_root)
      assert {:ok, %{codec: ^codec}} = Audio.probe(output)
    end
  end

  test "source allocation removes its new directory when hardening fails", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    parent = self()

    chmod_fun = fn path, mode ->
      send(parent, {:source_chmod, path, mode})
      {:error, :eacces}
    end

    assert {:error, :source_allocation_failed} =
             Storage.allocate_source_attempt(reservation,
               root: storage_root,
               source_chmod_fun: chmod_fun
             )

    assert_receive {:source_chmod, attempt_path, 0o700}
    refute File.exists?(attempt_path)

    book_path = Path.join(storage_root, reservation.storage_directory)
    assert File.ls!(book_path) == [".sound-shelf-owner"]
    assert :ok = Storage.discard_reservation(reservation, root: storage_root)
  end

  test "source completion refuses absent, malformed, mismatched and symlink outputs", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    assert {:ok, absent} = Storage.allocate_source_attempt(reservation, root: storage_root)

    assert {:error, _reason} =
             Storage.finish_source_attempt(absent, :mp3, root: storage_root)

    assert {:error, _reason} =
             Storage.finish_source_attempt(absent, :wav, root: storage_root)

    assert {:ok, malformed} = Storage.allocate_source_attempt(reservation, root: storage_root)
    malformed_path = Path.join(malformed.absolute_directory, "source.mp3")
    File.write!(malformed_path, "not audio")

    assert {:error, _reason} =
             Storage.finish_source_attempt(malformed, :mp3, root: storage_root)

    assert {:ok, mismatched} = Storage.allocate_source_attempt(reservation, root: storage_root)
    mismatched_path = Path.join(mismatched.absolute_directory, "source.m4a")
    root |> MediaFixtures.audio("mp3", "libmp3lame") |> File.cp!(mismatched_path)

    assert {:error, _reason} =
             Storage.finish_source_attempt(mismatched, :m4a, root: storage_root)

    assert {:ok, linked} = Storage.allocate_source_attempt(reservation, root: storage_root)
    outside = MediaFixtures.audio(root, "mp3", "libmp3lame")
    outside_bytes = File.read!(outside)
    linked_path = Path.join(linked.absolute_directory, "source.mp3")
    :ok = File.ln_s(outside, linked_path)

    assert {:error, _reason} =
             Storage.finish_source_attempt(linked, :mp3, root: storage_root)

    assert File.lstat!(linked_path).type == :symlink
    assert File.read!(outside) == outside_bytes
  end

  test "source resolution accepts only the exact owned generated source shape", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    assert {:ok, other} =
             Storage.reserve_audiobook(%{author: "Author", title: "Other"}, root: storage_root)

    assert {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
    output = Path.join(attempt.absolute_directory, "source.mp3")
    root |> MediaFixtures.audio("mp3", "libmp3lame") |> File.cp!(output)
    assert {:ok, reference} = Storage.finish_source_attempt(attempt, :mp3, root: storage_root)

    source_name = Path.basename(attempt.source_directory)

    invalid_paths = [
      output,
      "../outside.mp3",
      reservation.storage_directory <> "/.sound-shelf-owner",
      reservation.storage_directory <>
        "/.attempt-01234567-89ab-7def-8012-3456789abcdef/candidate.mp3",
      reservation.storage_directory <> "/.source-not-a-uuid/source.mp3",
      reservation.storage_directory <> "/" <> source_name <> "/other.mp3",
      other.storage_directory <> "/" <> source_name <> "/source.mp3"
    ]

    for source_path <- invalid_paths do
      assert {:error, :invalid_reference} =
               Storage.resolve_source(%{reference | source_path: source_path}, root: storage_root)
    end

    assert {:error, :invalid_reference} =
             Storage.resolve_source(
               %{reference | audiobook_id: "00000000-0000-7000-8000-000000000000"},
               root: storage_root
             )

    saved = output <> ".saved"
    File.rename!(output, saved)
    :ok = File.ln_s(saved, output)
    assert {:error, :invalid_reference} = Storage.resolve_source(reference, root: storage_root)
    assert File.regular?(saved)
  end

  test "source discard targets only the declared attempt and format", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    assert {:ok, partial} = Storage.allocate_source_attempt(reservation, root: storage_root)
    partial_path = Path.join(partial.absolute_directory, "source.mp3")
    File.write!(partial_path, "partial recording")

    assert {:ok, completed_attempt} =
             Storage.allocate_source_attempt(reservation, root: storage_root)

    completed_path = Path.join(completed_attempt.absolute_directory, "source.m4a")
    root |> MediaFixtures.audio("m4a", "aac") |> File.cp!(completed_path)

    assert {:ok, completed} =
             Storage.finish_source_attempt(completed_attempt, :m4a, root: storage_root)

    completed_bytes = File.read!(completed_path)
    book_path = Path.join(storage_root, reservation.storage_directory)
    marker = Path.join(book_path, ".sound-shelf-owner")
    marker_bytes = File.read!(marker)

    candidate =
      Path.join(
        book_path,
        ".attempt-01234567-89ab-7def-8012-3456789abcdef/candidate.mp3"
      )

    candidate |> Path.dirname() |> File.mkdir_p!()
    File.write!(candidate, "preserve candidate")

    assert {:error, :invalid_reference} =
             Storage.discard_source_attempt(completed, :mp3, root: storage_root)

    assert File.read!(completed_path) == completed_bytes
    assert :ok = Storage.discard_source_attempt(partial, :mp3, root: storage_root)
    refute File.exists?(partial.absolute_directory)
    assert :ok = Storage.discard_source_attempt(partial, :mp3, root: storage_root)
    assert File.read!(completed_path) == completed_bytes
    assert File.read!(candidate) == "preserve candidate"
    assert File.read!(marker) == marker_bytes

    assert :ok = Storage.discard_source_attempt(completed, :m4a, root: storage_root)
    refute File.exists?(completed_attempt.absolute_directory)
    assert File.read!(candidate) == "preserve candidate"
    assert File.read!(marker) == marker_bytes
  end

  test "source discard preserves unexpected files and refuses symlinks", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    assert {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
    source = Path.join(attempt.absolute_directory, "source.mp3")
    other = Path.join(attempt.absolute_directory, "source.m4a")
    File.write!(source, "partial mp3")
    File.write!(other, "preserve other source")

    assert {:error, :unexpected_files} =
             Storage.discard_source_attempt(attempt, :mp3, root: storage_root)

    refute File.exists?(source)
    assert File.read!(other) == "preserve other source"
    assert File.dir?(attempt.absolute_directory)

    assert {:ok, linked} = Storage.allocate_source_attempt(reservation, root: storage_root)
    outside = Path.join(root, "outside-sentinel")
    File.write!(outside, "preserve outside")
    linked_source = Path.join(linked.absolute_directory, "source.mp3")
    :ok = File.ln_s(outside, linked_source)

    assert {:error, :cleanup_failed} =
             Storage.discard_source_attempt(linked, :mp3, root: storage_root)

    assert File.lstat!(linked_source).type == :symlink
    assert File.read!(outside) == "preserve outside"
  end

  defp recording_close(parent, handle, fail?) do
    fn file ->
      result = File.close(file)
      send(parent, {:storage_handle_closed, handle, result})
      if fail? and result == :ok, do: {:error, :eio}, else: result
    end
  end

  defp stat_overrides(overrides) do
    overrides = Map.new(overrides, fn {path, attributes} -> {Path.expand(path), attributes} end)

    fn path ->
      case {File.lstat(path), Map.fetch(overrides, Path.expand(path))} do
        {{:ok, stat}, {:ok, %{uid: uid, mode: mode}}} -> {:ok, %{stat | uid: uid, mode: mode}}
        {{:ok, stat}, :error} -> {:ok, stat}
        {error, _override} -> error
      end
    end
  end

  # Builds an owned reservation, a private source attempt holding plain bytes
  # and the matching finished reference — no media probe needed.
  defp finished_source(storage_root) do
    {:ok, reservation} =
      Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
    source = Path.join(attempt.absolute_directory, "source.mp3")
    File.write!(source, "source bytes")
    File.chmod!(source, 0o600)

    reference = %Source{
      audiobook_id: reservation.audiobook_id,
      storage_directory: reservation.storage_directory,
      source_path: attempt.source_directory <> "/source.mp3"
    }

    assert {:ok, ^source} = Storage.resolve_source(reference, root: storage_root)

    {reference, source}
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
    {:ok, sibling_path} = Storage.resolve_source(second, root: storage_root)
    sibling_bytes = File.read!(sibling_path)

    assert :ok = Storage.discard_source_attempt(first, :mp3, root: storage_root)
    assert :ok = Storage.discard_reservation(first, root: storage_root)
    assert {:error, _reason} = Storage.resolve_source(first, root: storage_root)
    assert {:ok, ^sibling_path} = Storage.resolve_source(second, root: storage_root)
    assert File.read!(sibling_path) == sibling_bytes
  end

  test "a source that grows during copying is stopped by the byte limit and keeps an existing reservation",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = Path.join(root, "input.mp3")
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    File.cp!(fixture, input)
    size = File.stat!(input).size
    upload = %{path: input, filename: "input.mp3"}
    metadata = %{author: "Author", title: "Book"}

    assert {:ok, existing} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    existing_source = Path.join(storage_root, existing.source_path)
    existing_bytes = File.read!(existing_source)
    growth_counter = :counters.new(1, [])

    # The source grows once, while the copy is already reading it.
    read_fun = fn source, bytes ->
      if :counters.get(growth_counter, 1) == 0 do
        :counters.add(growth_counter, 1, 1)
        File.write!(input, File.read!(fixture), [:append])
      end

      IO.binread(source, bytes)
    end

    assert {:error, :upload_too_large} =
             Storage.stage_upload(upload, metadata,
               root: storage_root,
               max_upload_bytes: size,
               copy_read_fun: read_fun
             )

    assert File.read!(existing_source) == existing_bytes
    assert {:ok, ^existing_source} = Storage.resolve_source(existing, root: storage_root)
    assert storage_root |> Path.join("Author") |> File.ls!() == ["Book"]
    refute storage_root |> Path.join("Author/Book (1)") |> File.exists?()
  end

  test "returns :reservation_exhausted and preserves every occupied reservation name", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    author_path = Path.join(storage_root, "Author")
    File.mkdir_p!(storage_root)
    File.chmod!(storage_root, 0o700)
    File.mkdir_p!(author_path)
    File.chmod!(author_path, 0o700)

    occupied =
      for attempt <- 0..99 do
        name = if attempt == 0, do: "Book", else: "Book (#{attempt})"
        author_path |> Path.join(name) |> File.mkdir!()
        [author_path, name, "occupied"] |> Path.join() |> File.write!(name)
        name
      end

    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:error, :reservation_exhausted} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert author_path |> File.ls!() |> Enum.sort() == Enum.sort(occupied)
    refute author_path |> Path.join("Book (100)") |> File.exists?()

    for name <- occupied do
      assert [author_path, name, "occupied"] |> Path.join() |> File.read!() == name
    end
  end

  test "a late directory sync failure cannot return success and keeps unrelated files", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    book_path = Path.join(storage_root, "Author/Book")

    assert {:ok, sibling} =
             Storage.stage_upload(upload, %{author: "Author", title: "Other"}, options)

    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)
    outside_sentinel = Path.join(root, "outside-sentinel")
    File.write!(outside_sentinel, "preserve outside")

    sync_fun = fn path ->
      if path == book_path, do: {:error, :sync_failed}, else: :ok
    end

    assert {:error, :sync_failed} =
             Storage.stage_upload(
               upload,
               %{author: "Author", title: "Book"},
               Keyword.put(options, :sync_directory_fun, sync_fun)
             )

    assert storage_root |> Path.join("Author") |> File.ls!() == ["Other"]
    assert File.read!(sibling_source) == sibling_bytes
    assert File.read!(outside_sentinel) == "preserve outside"
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
  end

  test "a late directory sync failure keeps its primary error when cleanup is refused", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    options = [root: storage_root, max_upload_bytes: 1_000_000]
    upload = %{path: input, filename: "book.mp3"}
    book_path = Path.join(storage_root, "Author/Book")

    sync_fun = fn path ->
      if path == book_path do
        path |> Path.join("unexpected") |> File.write!("preserve unowned file")
        {:error, :sync_failed}
      else
        :ok
      end
    end

    log =
      capture_log(fn ->
        assert {:error, :sync_failed} =
                 Storage.stage_upload(
                   upload,
                   %{author: "Author", title: "Book"},
                   Keyword.put(options, :sync_directory_fun, sync_fun)
                 )
      end)

    assert log =~ "upload_staging_cleanup_failed"
    assert log =~ "reason=sync_failed"
    assert book_path |> Path.join("unexpected") |> File.read!() == "preserve unowned file"
    assert book_path |> Path.join(".sound-shelf-owner") |> File.regular?()
    refute book_path |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".source-"))
  end

  test "allocates a private generated attempt directory with an absent candidate path", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      input = MediaFixtures.audio(root, extension, encoder)

      assert {:ok, reference} =
               Storage.stage_upload(
                 %{path: input, filename: "book.#{extension}"},
                 %{author: "Author", title: "Book #{extension}"},
                 root: storage_root,
                 max_upload_bytes: 1_000_000
               )

      assert {:ok, attempt} =
               Storage.allocate_candidate_attempt(reference, root: storage_root)

      book_path = Path.join(storage_root, reference.storage_directory)
      attempt_path = Path.join(storage_root, attempt.attempt_directory)
      basename = "candidate.#{extension}"

      assert Path.dirname(attempt_path) == book_path
      assert File.dir?(attempt_path)
      assert File.stat!(attempt_path).mode |> Bitwise.band(0o077) == 0
      assert attempt.source.audiobook_id == reference.audiobook_id
      assert attempt.source.storage_directory == reference.storage_directory
      assert attempt.source.source_path == reference.source_path

      refute File.exists?(attempt.candidate_path)
      assert Path.basename(attempt.candidate_path) == basename
      assert attempt.candidate_reference == attempt.attempt_directory <> "/" <> basename
      refute Path.type(attempt.candidate_reference) == :absolute
      assert Path.dirname(attempt.candidate_path) == attempt_path
    end
  end

  test "each allocation uses a new generated attempt directory and overwrites nothing", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, first} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(first.candidate_path, "first candidate bytes")

    assert {:ok, second} = Storage.allocate_candidate_attempt(reference, root: storage_root)

    refute first.attempt_directory == second.attempt_directory
    refute first.candidate_path == second.candidate_path
    refute File.exists?(second.candidate_path)
    assert File.read!(first.candidate_path) == "first candidate bytes"
  end

  test "refuses to allocate an attempt for a reservation it does not own", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    book_path = Path.join(storage_root, reference.storage_directory)

    assert {:error, :not_owned} =
             Storage.allocate_candidate_attempt(
               %{reference | audiobook_id: "00000000-0000-7000-8000-000000000000"},
               root: storage_root
             )

    assert {:error, :invalid_reference} =
             Storage.allocate_candidate_attempt(%{reference | source_path: "../outside"},
               root: storage_root
             )

    source_directory = reference.source_path |> Path.dirname() |> Path.basename()

    assert book_path |> File.ls!() |> Enum.sort() == [
             ".sound-shelf-owner",
             source_directory
           ]
  end

  test "discards only this attempt's candidate and empty directory and retains the source", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    source = Path.join(storage_root, reference.source_path)
    source_bytes = File.read!(source)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    refute File.exists?(attempt.candidate_path)
    refute storage_root |> Path.join(attempt.attempt_directory) |> File.exists?()
    assert File.read!(source) == source_bytes
    assert {:ok, ^source} = Storage.resolve_source(reference, root: storage_root)

    assert [storage_root, reference.storage_directory, ".sound-shelf-owner"]
           |> Path.join()
           |> File.regular?()
  end

  test "unfinished source attempts are typed allocations, not maps", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")

    {:ok, reservation} =
      Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    {:ok, attempt} = Storage.allocate_source_attempt(reservation, root: storage_root)
    assert %SourceAttempt{} = attempt

    source = Path.join(attempt.absolute_directory, "source.mp3")
    File.write!(source, "source bytes")
    File.chmod!(source, 0o600)

    plain = Map.from_struct(attempt)

    assert {:error, :invalid_reference} =
             Storage.finish_source_attempt(plain, :mp3, root: storage_root)

    assert {:error, :invalid_reference} =
             Storage.discard_source_attempt(plain, :mp3, root: storage_root)

    assert File.read!(source) == "source bytes"

    # The typed allocation cleans the unfinished source lifecycle only.
    assert :ok = Storage.discard_source_attempt(attempt, :mp3, root: storage_root)
    refute File.exists?(source)
    refute storage_root |> Path.join(attempt.source_directory) |> File.exists?()
    assert storage_root |> Path.join(reservation.storage_directory) |> File.dir?()
  end

  test "the finished-source lifecycle resolves, then discards only its source", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, source} = finished_source(storage_root)
    attempt_directory = Path.dirname(source)

    assert {:ok, ^source} = Storage.resolve_source(reference, root: storage_root)

    assert :ok = Storage.discard_source_attempt(reference, :mp3, root: storage_root)

    refute File.exists?(source)
    refute File.dir?(attempt_directory)
    assert storage_root |> Path.join(reference.storage_directory) |> File.dir?()
  end

  test "source entry points refuse plain maps and keep every source byte", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, source} = finished_source(storage_root)
    plain = Map.from_struct(reference)

    assert {:error, :invalid_reference} = Storage.resolve_source(plain, root: storage_root)
    assert {:error, :invalid_reference} = Storage.expected_master_path(plain, "Book")

    assert {:error, :invalid_reference} =
             Storage.allocate_candidate_attempt(plain, root: storage_root)

    assert {:error, :invalid_reference} =
             Storage.discard_source_attempt(plain, :mp3, root: storage_root)

    assert File.read!(source) == "source bytes"
    assert {:ok, ^source} = Storage.resolve_source(reference, root: storage_root)
  end

  test "cover and master entry points refuse plain maps and keep every file", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")

    {:ok, reservation} =
      Storage.reserve_audiobook(%{author: "Author", title: "Book"}, root: storage_root)

    {:ok, cover} = Storage.store_cover(reservation, <<1, 2, 3>>, "image/png", root: storage_root)
    assert %Cover{} = cover

    {reference, _source} = finished_source(storage_root)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, "Book", root: storage_root)

    master = %Master{
      audiobook_id: reference.audiobook_id,
      storage_directory: reference.storage_directory,
      master_path: master_path
    }

    assert {:error, :cover_unavailable} =
             cover |> Map.from_struct() |> Storage.resolve_cover(root: storage_root)

    assert {:error, :invalid_reference} =
             master |> Map.from_struct() |> Storage.resolve_master(root: storage_root)

    # The typed references still resolve the same owned files.
    assert {:ok, cover_path} = Storage.resolve_cover(cover, root: storage_root)
    assert File.read!(cover_path) == <<1, 2, 3>>

    assert {:ok, master_path_absolute} = Storage.resolve_master(master, root: storage_root)
    assert File.read!(master_path_absolute) == "candidate bytes"
  end

  test "candidate and publication descriptors require the nested source struct", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {reference, source} = finished_source(storage_root)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    # The descriptor is a typed attempt carrying the identical source struct.
    assert %CandidateAttempt{} = attempt
    assert %Source{} = attempt.source
    assert attempt.source == reference

    plain = Map.from_struct(reference)
    nested_plain = %{attempt | source: plain}
    descriptor_plain = Map.from_struct(attempt)

    flat =
      Map.merge(plain, %{
        attempt_directory: attempt.attempt_directory,
        candidate_reference: attempt.candidate_reference
      })

    for descriptor <- [nested_plain, descriptor_plain, flat] do
      assert {:error, :invalid_reference} =
               Storage.discard_candidate_attempt(descriptor, root: storage_root)

      assert {:error, :invalid_reference} =
               Storage.publish_master(descriptor, "Book", root: storage_root)
    end

    # Non-map outer descriptors get the same bounded refusal, not an error.
    for term <- [nil, [], "descriptor"] do
      assert {:error, :invalid_reference} =
               Storage.discard_candidate_attempt(term, root: storage_root)

      assert {:error, :invalid_reference} =
               Storage.publish_master(term, "Book", root: storage_root)
    end

    assert File.read!(attempt.candidate_path) == "candidate bytes"
    assert File.read!(source) == "source bytes"

    {:ok, master} = Storage.expected_master_path(reference, "Book")
    refute storage_root |> Path.join(master) |> File.exists?()
  end

  test "candidate cleanup works after its source is absent and retains the reservation", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")
    source = Path.join(storage_root, reference.source_path)
    File.rm!(source)

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)
    refute storage_root |> Path.join(attempt.attempt_directory) |> File.exists?()
    refute File.exists?(source)
    assert source |> Path.dirname() |> File.dir?()

    assert [storage_root, reference.storage_directory, ".sound-shelf-owner"]
           |> Path.join()
           |> File.regular?()
  end

  test "M4A cleanup removes only its owned candidate.m4a and empty attempt directory", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "m4a", "aac")
    sibling_input = MediaFixtures.audio(root, "mp3", "libmp3lame")
    options = [root: storage_root, max_upload_bytes: 1_000_000]

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.m4a"},
               %{author: "Author", title: "Book"},
               options
             )

    assert {:ok, sibling} =
             Storage.stage_upload(
               %{path: sibling_input, filename: "other.mp3"},
               %{author: "Author", title: "Other"},
               options
             )

    source = Path.join(storage_root, reference.source_path)
    source_bytes = File.read!(source)
    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)

    assert {:ok, first} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    assert Path.basename(first.candidate_path) == "candidate.m4a"
    File.write!(first.candidate_path, "first candidate bytes")

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    refute attempt.attempt_directory == first.attempt_directory
    refute File.exists?(attempt.candidate_path)
    assert File.read!(first.candidate_path) == "first candidate bytes"

    attempt_path = Path.dirname(attempt.candidate_path)
    outside = Path.join(root, "outside-sentinel")
    File.write!(outside, "preserve outside")
    :ok = File.ln_s(outside, attempt.candidate_path)

    assert {:error, :cleanup_failed} =
             Storage.discard_candidate_attempt(attempt, root: storage_root)

    assert File.read!(outside) == "preserve outside"
    assert File.lstat!(attempt.candidate_path).type == :symlink
    File.rm!(attempt.candidate_path)

    File.write!(attempt.candidate_path, "candidate bytes")

    assert {:error, :not_owned} =
             Storage.discard_candidate_attempt(
               %{
                 attempt
                 | source: %{
                     attempt.source
                     | audiobook_id: "00000000-0000-7000-8000-000000000000"
                   }
               },
               root: storage_root
             )

    assert {:error, :invalid_reference} =
             Storage.discard_candidate_attempt(
               %{attempt | attempt_directory: "../outside"},
               root: storage_root
             )

    assert File.read!(attempt.candidate_path) == "candidate bytes"

    stray_candidate = Path.join(attempt_path, "candidate.mp3")
    File.write!(stray_candidate, "unrelated candidate name")

    assert {:error, :unexpected_files} =
             Storage.discard_candidate_attempt(attempt, root: storage_root)

    refute File.exists?(attempt.candidate_path)
    assert File.read!(stray_candidate) == "unrelated candidate name"
    assert File.dir?(attempt_path)

    File.rm!(stray_candidate)
    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    refute File.exists?(attempt_path)
    assert File.read!(source) == source_bytes
    assert File.read!(sibling_source) == sibling_bytes
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
    assert File.read!(first.candidate_path) == "first candidate bytes"

    assert [storage_root, reference.storage_directory, ".sound-shelf-owner"]
           |> Path.join()
           |> File.regular?()
  end

  test "cleanup leaves unexpected files and nested directories alone", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    source = Path.join(storage_root, reference.source_path)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    attempt_path = Path.dirname(attempt.candidate_path)
    File.write!(attempt.candidate_path, "candidate bytes")
    attempt_path |> Path.join("unexpected") |> File.write!("preserve unowned file")
    attempt_path |> Path.join("nested") |> File.mkdir!()
    [attempt_path, "nested", "keep"] |> Path.join() |> File.write!("preserve nested file")

    assert {:error, :unexpected_files} =
             Storage.discard_candidate_attempt(attempt, root: storage_root)

    refute File.exists?(attempt.candidate_path)
    assert attempt_path |> Path.join("unexpected") |> File.read!() == "preserve unowned file"

    assert [attempt_path, "nested", "keep"] |> Path.join() |> File.read!() ==
             "preserve nested file"

    assert File.dir?(attempt_path)
    assert File.regular?(source)
  end

  test "cleanup refuses a candidate that is not an owned regular file", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)

    outside = Path.join(root, "outside-sentinel")
    File.write!(outside, "preserve outside")
    :ok = File.ln_s(outside, attempt.candidate_path)

    assert {:error, :cleanup_failed} =
             Storage.discard_candidate_attempt(attempt, root: storage_root)

    assert File.read!(outside) == "preserve outside"
    assert File.lstat!(attempt.candidate_path).type == :symlink
    assert attempt.candidate_path |> Path.dirname() |> File.dir?()
  end

  test "cleanup of a forged attempt removes nothing", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")
    attempt_path = Path.dirname(attempt.candidate_path)

    forged_owner = %{
      attempt
      | source: %{attempt.source | audiobook_id: "00000000-0000-7000-8000-000000000000"}
    }

    assert {:error, :not_owned} =
             Storage.discard_candidate_attempt(forged_owner, root: storage_root)

    assert {:error, :invalid_reference} =
             Storage.discard_candidate_attempt(
               %{attempt | attempt_directory: "../outside"},
               root: storage_root
             )

    assert File.read!(attempt.candidate_path) == "candidate bytes"
    assert File.dir?(attempt_path)
  end

  test "cleanup of one attempt leaves unrelated books untouched", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "Author", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, sibling} =
             Storage.stage_upload(
               %{path: input, filename: "other.mp3"},
               %{author: "Author", title: "Other"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    sibling_source = Path.join(storage_root, sibling.source_path)
    sibling_bytes = File.read!(sibling_source)

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    assert File.read!(sibling_source) == sibling_bytes
    assert {:ok, ^sibling_source} = Storage.resolve_source(sibling, root: storage_root)
    assert storage_root |> Path.join(reference.source_path) |> File.regular?()
  end

  test "publishes an MP3 and an M4A candidate under deterministic sanitized master names", %{
    tmp_dir: root
  } do
    title = "Zwölf Gesänge / Teil 1"

    for {extension, encoder} <- [{"mp3", "libmp3lame"}, {"m4a", "aac"}] do
      storage_root = Path.join(root, "storage-#{extension}")
      input = MediaFixtures.audio(root, extension, encoder)

      assert {:ok, reference} =
               Storage.stage_upload(
                 %{path: input, filename: "book.#{extension}"},
                 %{author: "A. Writer", title: title},
                 root: storage_root,
                 max_upload_bytes: 1_000_000
               )

      assert reference.storage_directory == "A. Writer/Zwölf Gesänge Teil 1"

      assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
      File.write!(attempt.candidate_path, "candidate bytes")

      assert {:ok, %{master_path: master_path}} =
               Storage.publish_master(attempt, title, root: storage_root)

      assert master_path ==
               "A. Writer/Zwölf Gesänge Teil 1/Zwölf Gesänge Teil 1." <> extension

      assert {:ok, ^master_path} = Storage.expected_master_path(reference, title)

      master = Path.join(storage_root, master_path)

      assert File.read!(master) == "candidate bytes"
      assert File.stat!(master).mode |> Bitwise.band(0o777) == 0o600
      assert File.stat!(master).inode == File.stat!(attempt.candidate_path).inode
      assert File.stat!(master).links == 2
    end
  end

  test "keeps the reserved collision directory unchanged and names each master after its title",
       %{
         tmp_dir: root
       } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    for expected_directory <- ["A. Writer/Book", "A. Writer/Book (1)"] do
      assert {:ok, reference} =
               Storage.stage_upload(
                 %{path: input, filename: "book.mp3"},
                 %{author: "A. Writer", title: "Book"},
                 root: storage_root,
                 max_upload_bytes: 1_000_000
               )

      assert reference.storage_directory == expected_directory

      assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
      File.write!(attempt.candidate_path, "candidate bytes")

      assert {:ok, %{master_path: master_path}} =
               Storage.publish_master(attempt, "Book", root: storage_root)

      assert master_path == expected_directory <> "/Book.mp3"
      assert storage_root |> Path.join(expected_directory) |> File.dir?()
    end
  end

  test "refuses to overwrite an existing master and keeps the rejected candidate", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, first} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(first.candidate_path, "first candidate")

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(first, "Book", root: storage_root)

    master = Path.join(storage_root, master_path)

    assert {:ok, second} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(second.candidate_path, "second candidate")

    assert {:error, :master_exists} =
             Storage.publish_master(second, "Book", root: storage_root)

    assert File.read!(master) == "first candidate"
    assert File.read!(second.candidate_path) == "second candidate"
  end

  test "keeps the linked master after a late directory sync failure", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    book_path = Path.join(storage_root, reference.storage_directory)

    sync_fun = fn path ->
      if path == book_path, do: {:error, :sync_failed}, else: :ok
    end

    assert {:error, :sync_failed} =
             Storage.publish_master(attempt, "Book",
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    master = Path.join(book_path, "Book.mp3")

    assert File.read!(master) == "candidate bytes"
    assert File.stat!(master).inode == File.stat!(attempt.candidate_path).inode
  end

  test "refuses a foreign book, a traversing candidate and a symlinked candidate", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, other} =
             Storage.stage_upload(
               %{path: input, filename: "other.mp3"},
               %{author: "A. Writer", title: "Other"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")
    attempt_name = Path.basename(attempt.attempt_directory)

    assert {:error, :not_owned} =
             Storage.publish_master(
               %{attempt | source: %{attempt.source | audiobook_id: other.audiobook_id}},
               "Book",
               root: storage_root
             )

    assert {:error, :invalid_reference} =
             Storage.publish_master(
               %{
                 attempt
                 | candidate_reference: reference.storage_directory <> "/../Other/candidate.mp3"
               },
               "Book",
               root: storage_root
             )

    assert {:error, :invalid_reference} =
             Storage.publish_master(
               %{
                 attempt
                 | candidate_reference: other.storage_directory <> "/" <> attempt_name <> "/candidate.mp3"
               },
               "Book",
               root: storage_root
             )

    outside = Path.join(root, "outside")
    File.write!(outside, "preserve outside")
    File.rm!(attempt.candidate_path)
    :ok = File.ln_s(outside, attempt.candidate_path)

    assert {:error, :unsafe_file} =
             Storage.publish_master(attempt, "Book", root: storage_root)

    assert File.read!(outside) == "preserve outside"
    refute storage_root |> Path.join(reference.storage_directory <> "/Book.mp3") |> File.exists?()
  end

  test "resolves an owned master and refuses a missing, foreign or symlinked master", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, other} =
             Storage.stage_upload(
               %{path: input, filename: "other.mp3"},
               %{author: "A. Writer", title: "Other"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, "Book", root: storage_root)

    master = Path.join(storage_root, master_path)

    owned = %Master{
      audiobook_id: reference.audiobook_id,
      storage_directory: reference.storage_directory,
      master_path: master_path
    }

    assert {:ok, ^master} =
             Storage.resolve_master(%{owned | master_path: master_path}, root: storage_root)

    assert {:error, :master_missing} =
             Storage.resolve_master(
               %{owned | master_path: reference.storage_directory <> "/Other.mp3"},
               root: storage_root
             )

    assert {:error, :invalid_reference} =
             Storage.resolve_master(
               %{owned | master_path: other.storage_directory <> "/Other.mp3"},
               root: storage_root
             )

    assert {:error, :not_owned} =
             Storage.resolve_master(
               %{owned | audiobook_id: other.audiobook_id, master_path: master_path},
               root: storage_root
             )

    outside = Path.join(root, "outside")
    File.write!(outside, "preserve outside")
    File.rm!(master)
    :ok = File.ln_s(outside, master)

    assert {:error, :unsafe_file} =
             Storage.resolve_master(%{owned | master_path: master_path}, root: storage_root)

    assert File.read!(outside) == "preserve outside"
  end

  test "cleans only the published candidate link and keeps the master, source and marker", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    input = MediaFixtures.audio(root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: "Book"},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "candidate bytes")

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, "Book", root: storage_root)

    master = Path.join(storage_root, master_path)
    source = Path.join(storage_root, reference.source_path)
    marker = Path.join([storage_root, reference.storage_directory, ".sound-shelf-owner"])

    assert :ok = Storage.discard_candidate_attempt(attempt, root: storage_root)

    refute File.exists?(attempt.candidate_path)
    refute storage_root |> Path.join(attempt.attempt_directory) |> File.exists?()
    assert File.read!(master) == "candidate bytes"
    assert File.regular?(source)
    assert File.regular?(marker)

    assert {:ok, other_attempt} =
             Storage.allocate_candidate_attempt(reference, root: storage_root)

    File.write!(other_attempt.candidate_path, "second candidate")

    unexpected =
      other_attempt.candidate_path |> Path.dirname() |> Path.join("unexpected")

    File.write!(unexpected, "preserve unexpected")

    assert {:error, :unexpected_files} =
             Storage.discard_candidate_attempt(other_attempt, root: storage_root)

    refute File.exists?(other_attempt.candidate_path)
    assert File.read!(unexpected) == "preserve unexpected"
    assert File.read!(master) == "candidate bytes"
    assert File.regular?(source)
    assert File.regular?(marker)
  end
end
