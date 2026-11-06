defmodule SoundShelf.Library.CoverReadTest do
  @moduledoc """
  The trusted resolution of an audiobook's owned supplied cover.

  The action takes the audiobook ID and nothing else. It reloads the record,
  distinguishes an unknown audiobook, an audiobook without a recorded cover
  and one whose recorded cover cannot be served, and it resolves the cover
  through the storage module's checked owned-cover resolution.

  A saved cover is independent of the audio state, so a processing, a ready
  and a failed audiobook all resolve the same owned cover.

  The result is technical file information for trusted server code. It is
  never a public response.
  """

  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Media
  alias SoundShelf.Storage

  @moduletag :tmp_dir

  @title "The Long Book"
  @author "A. Writer"

  # Small stand-ins for the stored bytes. The storage layer stores bytes
  # without inspecting them, so the tests need no media tools.
  @jpeg <<255, 216, 255, 224, 0, 16, "JFIF", 0, 1, 1, 255, 217>>
  @png <<137, 80, 78, 71, 13, 10, 26, 10, 0, 0, 0, 13, "IHDR", 0, 0, 0, 1, 0, 0, 0, 1, 8, 6, 0, 0, 0, "IEND">>

  test "a processing audiobook resolves its owned JPEG cover", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :available
    assert cover.media_type == "image/jpeg"
    assert cover.bytes == @jpeg

    cover_file = Path.join(storage_root, cover_path)

    assert cover.bytes == File.read!(cover_file)
  end

  test "a processing audiobook resolves its owned PNG cover", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "png")

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :available
    assert cover.media_type == "image/png"
    assert cover.bytes == @png

    cover_file = Path.join(storage_root, cover_path)

    assert cover.bytes == File.read!(cover_file)
  end

  test "a ready audiobook resolves its cover", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{},
               private_arguments: %{master_path: audiobook.storage_directory <> "/master.m4a"}
             )

    assert {:ok, cover} = cover_read(ready, storage_root)

    assert cover.outcome == :available
    assert cover.media_type == "image/jpeg"
    assert cover.bytes == @jpeg
  end

  test "a failed audiobook resolves its cover", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    assert {:ok, failed} =
             Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    assert {:ok, cover} = cover_read(failed, storage_root)

    assert cover.outcome == :available
    assert cover.media_type == "image/jpeg"
    assert cover.bytes == @jpeg
  end

  test "a malformed audiobook ID is not found" do
    assert {:ok, cover} = Library.cover_read("not-a-uuid")

    assert cover.outcome == :not_found
    assert cover.bytes == nil
    assert cover.media_type == nil
  end

  test "an unknown audiobook ID is not found" do
    assert {:ok, cover} = Library.cover_read(Ash.UUIDv7.generate())

    assert cover.outcome == :not_found
    assert cover.bytes == nil
  end

  test "an audiobook without a recorded cover has no cover" do
    audiobook = generate(audiobook())

    assert {:ok, cover} = Library.cover_read(audiobook.id)

    assert cover.outcome == :no_cover
    assert cover.bytes == nil
    assert cover.media_type == nil
  end

  test "an artwork warning without a saved cover is still no cover" do
    audiobook = generate(audiobook())

    assert {:ok, _warned} =
             Library.record_artwork_warning(audiobook, %{},
               private_arguments: %{cover_error: "supplied cover could not be fetched"}
             )

    assert {:ok, cover} = Library.cover_read(audiobook.id)

    assert cover.outcome == :no_cover
    assert cover.bytes == nil
  end

  test "a missing cover file is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.rm!(cover_file)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "an unreadable cover file is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.chmod!(cover_file, 0o000)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    if root_user?() do
      # A root user reads every file, so the unreadable case needs an ordinary user.
      assert cover.outcome == :available
    else
      assert cover.outcome == :unavailable
      assert cover.bytes == nil
    end
  end

  test "an empty cover file is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.write!(cover_file, "")

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a cover at the byte limit resolves", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)
    limit = Media.Cover.max_bytes()
    bytes = :binary.copy(<<1>>, limit)

    File.write!(cover_file, bytes)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :available
    assert cover.bytes == bytes
  end

  test "a cover one byte past the limit is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.write!(cover_file, :binary.copy(<<1>>, Media.Cover.max_bytes() + 1))

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a cover file that is not private is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)

    File.chmod!(cover_file, 0o644)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a symlinked cover is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)
    other = Path.join(storage_root, Path.dirname(cover_path) <> "/other.jpg")
    File.write!(other, "other bytes")
    File.chmod!(other, 0o600)
    File.rm!(cover_file)
    File.ln_s!(other, cover_file)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a symlinked book directory is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    book_directory = Path.join(storage_root, Path.dirname(cover_path))
    renamed = book_directory <> "-real"

    File.rename!(book_directory, renamed)
    File.ln_s!(renamed, book_directory)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a symlinked storage root is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    renamed = storage_root <> "-real"

    File.rename!(storage_root, renamed)
    File.ln_s!(renamed, storage_root)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a cover swapped for a symlink after the checks is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)
    book_directory = Path.dirname(cover_file)

    sentinel = Path.join(book_directory, "sentinel.txt")
    File.write!(sentinel, "review-only foreign sentinel")
    File.chmod!(sentinel, 0o600)

    # The injected stat function swaps the checked file for a symlink at the
    # moment the storage layer checks it, so the descriptor the action then
    # opens cannot be the file that passed the checks.
    stat_fun =
      swap_after_cover_stat(cover_file, fn ->
        checked = cover_file <> ".checked"
        File.rename!(cover_file, checked)
        File.ln_s!(sentinel, cover_file)
      end)

    assert {:ok, cover} = cover_read(audiobook, storage_root, stat_fun)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
    refute cover.bytes == "review-only foreign sentinel"
  end

  test "a cover swapped for another private file after the checks is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    cover_file = Path.join(storage_root, cover_path)
    book_directory = Path.dirname(cover_file)

    substitute = Path.join(book_directory, "substitute.jpg")
    File.write!(substitute, "substitute private bytes")
    File.chmod!(substitute, 0o600)

    stat_fun =
      swap_after_cover_stat(cover_file, fn ->
        checked = cover_file <> ".checked"
        File.rename!(cover_file, checked)
        File.rename!(substitute, cover_file)
      end)

    assert {:ok, cover} = cover_read(audiobook, storage_root, stat_fun)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a foreign owner marker is refused", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root, cover_path: cover_path} =
      covered_audiobook(root, "jpg")

    marker = Path.join([storage_root, Path.dirname(cover_path), ".sound-shelf-owner"])

    File.write!(
      marker,
      Jason.encode!(%{
        version: 2,
        audiobook_id: Ash.UUIDv7.generate(),
        storage_directory: Path.dirname(cover_path)
      })
    )

    File.chmod!(marker, 0o600)

    assert {:ok, cover} = cover_read(audiobook, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a recorded name that is not the owned cover name is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    assert {:ok, recorded} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{
                 cover_path: audiobook.storage_directory <> "/cover.gif",
                 cover_error: nil
               }
             )

    assert {:ok, cover} = cover_read(recorded, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "a recorded nested name is unavailable", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    assert {:ok, recorded} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{
                 cover_path: audiobook.storage_directory <> "/nested/cover.jpg",
                 cover_error: nil
               }
             )

    assert {:ok, cover} = cover_read(recorded, storage_root)

    assert cover.outcome == :unavailable
    assert cover.bytes == nil
  end

  test "the resolution writes nothing", %{tmp_dir: root} do
    %{audiobook: audiobook, storage_root: storage_root} = covered_audiobook(root, "jpg")

    before = Ash.get!(Audiobook, audiobook.id)

    assert {:ok, _cover} = cover_read(audiobook, storage_root)

    after_resolution = Ash.get!(Audiobook, audiobook.id)

    assert after_resolution.state == before.state
    assert after_resolution.cover_path == before.cover_path
    assert after_resolution.cover_error == before.cover_error
    assert after_resolution.updated_at == before.updated_at
  end

  test "the action takes the audiobook ID and nothing else" do
    action = Ash.Resource.Info.action(Audiobook, :cover_read)

    public = action.arguments |> Enum.filter(& &1.public?) |> Enum.map(& &1.name)
    private = action.arguments |> Enum.reject(& &1.public?) |> Enum.map(& &1.name)

    assert public == [:audiobook_id]
    assert private == [:storage_root, :stat_fun]
  end

  test "a caller cannot choose a path or a root" do
    audiobook = generate(audiobook())

    for input <- [%{path: "/etc/passwd"}, %{root: "/tmp"}, %{cover_path: "other/cover.png"}] do
      assert {:error, %Ash.Error.Invalid{}} = Library.cover_read(audiobook.id, input)
    end
  end

  # The trusted read of an audiobook's owned supplied cover. The stat
  # function is the storage layer's own checked-stat seam, injected through
  # the action's private arguments so a test can act between the last
  # checked stat and the open that follows it.
  defp cover_read(audiobook, storage_root, stat_fun \\ nil) do
    private =
      if stat_fun do
        %{storage_root: storage_root, stat_fun: stat_fun}
      else
        %{storage_root: storage_root}
      end

    Library.cover_read(audiobook.id, private_arguments: private)
  end

  # A stat function that behaves exactly like `File.lstat/1`, except that it
  # runs `swap.()` the first time the checked cover file itself is stat'ed —
  # after that stat produced its result and before the action opens the same
  # path. The swap happens once, at the check, so the test cannot pass or
  # fail depending on timing.
  defp swap_after_cover_stat(cover_file, swap) do
    fn path ->
      result = File.lstat(path)

      if path == cover_file and not Process.get(:cover_stat_swap, false) do
        Process.put(:cover_stat_swap, true)
        swap.()
      end

      result
    end
  end

  # An audiobook whose owned supplied cover was stored by the storage
  # module's own path, so the resolved cover is the one that was stored.
  defp covered_audiobook(root, extension) do
    storage_root = Path.join(root, "storage-#{extension}")

    assert {:ok, reservation} =
             Storage.reserve_audiobook(%{author: @author, title: @title}, root: storage_root)

    {bytes, content_type} =
      case extension do
        "jpg" -> {@jpeg, "image/jpeg"}
        "png" -> {@png, "image/png"}
      end

    assert {:ok, stored} =
             Storage.store_cover(reservation, bytes, content_type, root: storage_root)

    staged = %{
      audiobook_id: reservation.audiobook_id,
      storage_directory: reservation.storage_directory,
      source_path: reservation.storage_directory <> "/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }

    audiobook = generate(audiobook(staged_source: staged))

    assert {:ok, covered} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{cover_path: stored.cover_path, cover_error: nil}
             )

    %{
      audiobook: covered,
      storage_root: storage_root,
      cover_path: stored.cover_path,
      bytes: bytes
    }
  end

  # Whether the tests run as the root user, which reads every file.
  defp root_user? do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
    String.trim(uid) == "0"
  end
end
