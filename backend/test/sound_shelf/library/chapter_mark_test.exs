defmodule SoundShelf.Library.ChapterMarkTest do
  @moduledoc """
  The draft chapter starts of one audiobook.

  `mark` adds one validated position on an eligible book, idempotently on
  the book and position pair. `unmark` removes exactly one row.
  `list_for_book` returns the marks of one book in playback order; the
  chapter numbers are derived from that order and never stored.

  A position is markable when the audiobook exists and is ready, when its
  owned master can be resolved and probed, when the master carries no
  embedded chapters and when the position is inside the master's probed
  duration.
  """

  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Library
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "a valid position is marked and persisted", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 5_000)

    assert mark.audiobook_id == ready.id
    assert mark.position_ms == 5_000

    assert [stored] = Library.list_chapter_marks!(ready.id)
    assert stored.id == mark.id
    assert stored.position_ms == 5_000
  end

  test "the beginning of the book is a valid start", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 0)
    assert mark.position_ms == 0
  end

  test "a negative position is refused", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:error, error} = mark(ready, storage_root, -1)

    assert invalid?(error)
    assert Library.list_chapter_marks!(ready.id) == []
  end

  test "a position beyond the probed duration is refused", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    # The fixture is twelve seconds long, so this is far beyond its end.
    assert {:error, error} = mark(ready, storage_root, 999_999)

    assert error_code(error) == :out_of_duration
    assert Library.list_chapter_marks!(ready.id) == []
  end

  test "an unknown audiobook is not found", %{tmp_dir: root} do
    %{storage_root: storage_root} = ready_book(root)

    assert {:error, error} = mark(Ash.UUIDv7.generate(), storage_root, 1_000)
    assert error_code(error) == :not_found
  end

  test "a malformed audiobook ID is not found", %{tmp_dir: root} do
    %{storage_root: storage_root} = ready_book(root)

    assert {:error, error} = mark("not-a-uuid", storage_root, 1_000)
    assert error_code(error) == :not_found
  end

  test "a processing audiobook is not ready", %{tmp_dir: root} do
    %{storage_root: storage_root} = ready_book(root)
    audiobook = generate(audiobook())

    assert {:error, error} = mark(audiobook.id, storage_root, 1_000)
    assert error_code(error) == :not_ready
  end

  test "a failed audiobook is not ready", %{tmp_dir: root} do
    %{storage_root: storage_root} = ready_book(root)
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    assert {:error, error} = mark(failed.id, storage_root, 1_000)
    assert error_code(error) == :not_ready
  end

  test "a master with embedded chapters is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input_root = Path.join(root, "input")
    File.mkdir!(input_root)

    input = MediaFixtures.decorated(input_root, "mp3", "libmp3lame", chapters: :multiple)
    %{ready: ready} = ready_audiobook(storage_root, input)

    assert {:error, error} = mark(ready, storage_root, 1_000)
    assert error_code(error) == :embedded_chapters
    assert Library.list_chapter_marks!(ready.id) == []
  end

  test "re-marking the same position is idempotent", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, first} = mark(ready, storage_root, 5_000)
    assert {:ok, again} = mark(ready, storage_root, 5_000)

    assert again.id == first.id
    assert again.inserted_at == first.inserted_at

    assert [stored] = Library.list_chapter_marks!(ready.id)
    assert stored.position_ms == 5_000
  end

  test "two independent marks do not overwrite each other", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, _late} = mark(ready, storage_root, 9_000)
    assert {:ok, _early} = mark(ready, storage_root, 1_000)

    assert [%{position_ms: 1_000}, %{position_ms: 9_000}] =
             Library.list_chapter_marks!(ready.id)
  end

  test "marks of another book are neither listed nor overwritten", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)
    %{ready: other} = ready_book(root, "other")

    assert {:ok, _mark} = mark(ready, storage_root, 2_000)

    assert Library.list_chapter_marks!(other.id) == []
    assert [%{position_ms: 2_000}] = Library.list_chapter_marks!(ready.id)
  end

  test "unmark removes exactly one mark", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, first} = mark(ready, storage_root, 1_000)
    assert {:ok, second} = mark(ready, storage_root, 9_000)

    assert :ok = unmark(first, storage_root)

    assert [remaining] = Library.list_chapter_marks!(ready.id)
    assert remaining.id == second.id
  end

  test "unmarking the same mark twice fails the second time", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 1_000)
    assert :ok = unmark(mark, storage_root)

    assert {:error, _error} = unmark(mark, storage_root)
    assert Library.list_chapter_marks!(ready.id) == []
  end

  test "unmark is refused once the master carries embedded chapters", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_path} =
      ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 1_000)

    # The page that loaded while the book was chapterless can still hold the
    # mark, but the book has since gained embedded chapters — what a finished
    # book looks like — and editing it is over.
    input_root = Path.join(root, "input-embedded")
    File.mkdir!(input_root)
    embedded = MediaFixtures.decorated(input_root, "mp3", "libmp3lame", chapters: :multiple)
    File.cp!(embedded, master_path)
    # The copy re-creates the master with the umask's permissions, but the
    # owned-master resolution only serves a private file.
    File.chmod!(master_path, 0o600)

    assert {:error, error} = unmark(mark, storage_root)
    assert error_code(error) == :embedded_chapters
    assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
  end

  test "unmark is refused when the master is missing", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_path} =
      ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 1_000)

    File.rm!(master_path)

    assert {:error, error} = unmark(mark, storage_root)
    assert error_code(error) == :master_unavailable
    assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
  end

  test "unmark is refused as unavailable when the master is empty or unreadable", %{
    tmp_dir: root
  } do
    # An empty or unreadable master is the bounded unavailability of the
    # master itself, exactly as the served resolution always promised: the
    # edit is never refused as invalid media for a file nobody can even
    # read. The empty truncation keeps the owned private permissions, so the
    # resolution still serves the file and the availability decides.
    scenarios = [
      empty: &File.write!(&1, ""),
      unreadable: &File.chmod!(&1, 0)
    ]

    for {scenario, manipulate} <- scenarios do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_path} =
        ready_book(root, Atom.to_string(scenario))

      assert {:ok, mark} = mark(ready, storage_root, 1_000)

      manipulate.(master_path)

      assert {:error, error} = unmark(mark, storage_root)
      assert error_code(error) == :master_unavailable
      assert [%{position_ms: 1_000}] = Library.list_chapter_marks!(ready.id)
    end
  end

  test "the positions are listed in playback order, not insertion order", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    for position <- [9_000, 1_000, 5_000] do
      assert {:ok, _mark} = mark(ready, storage_root, position)
    end

    assert [first, second, third] = Library.list_chapter_marks!(ready.id)
    assert first.position_ms == 1_000
    assert second.position_ms == 5_000
    assert third.position_ms == 9_000
  end

  test "no number is stored on a mark", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, mark} = mark(ready, storage_root, 1_000)

    fields = Map.keys(mark)
    refute :number in fields
    refute :chapter_number in fields
    refute :position in fields
    refute :title in fields
  end

  # A ready audiobook whose owned master is a real twelve-second MP3 without
  # embedded chapters. The suffix keeps the storage roots of several books
  # in one test apart.
  defp ready_book(root, suffix \\ "book") do
    storage_root = Path.join(root, "storage-#{suffix}")
    input_root = Path.join(root, "input-#{suffix}")
    File.mkdir!(input_root)

    input = MediaFixtures.mono_mp3(input_root, "mono-#{suffix}.mp3")
    ready_audiobook(storage_root, input)
  end

  # Unmarking resolves the master through the same trusted per-call root.
  defp unmark(mark, storage_root) do
    Library.unmark_chapter(mark, private_arguments: %{storage_root: storage_root})
  end

  # The trusted per-call storage root is private input of the action.
  defp mark(audiobook, storage_root, position_ms) do
    audiobook_id = if is_binary(audiobook), do: audiobook, else: audiobook.id

    Library.mark_chapter(audiobook_id, %{position_ms: position_ms}, private_arguments: %{storage_root: storage_root})
  end

  defp invalid?(%{errors: errors}) when is_list(errors), do: errors != []
  defp invalid?(_error), do: false

  defp error_code(error) do
    error
    |> error_codes()
    |> Enum.find(& &1)
  end

  defp error_codes(%{errors: errors}) when is_list(errors) do
    Enum.flat_map(errors, &error_codes/1)
  end

  defp error_codes(%{vars: vars}) when is_list(vars) do
    case Keyword.get(vars, :code) do
      nil -> []
      code -> [code]
    end
  end

  defp error_codes(_error), do: []
end
