defmodule SoundShelf.Storage.ReplaceCandidateTest do
  @moduledoc """
  Fault-injection coverage of the candidate replacement ordering: the
  callback produces and verifies inside the protected window, a failure
  before the rename leaves the candidate byte-identical, and a failed sync
  after the rename is the distinct post-replacement outcome.
  """

  use ExUnit.Case, async: true

  import SoundShelf.MasterHelpers

  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "a successful replacement rewrites the candidate privately and cleans up", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)

    assert :ok =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert File.read!(candidate_file) == "remuxed candidate"
    assert {:ok, %File.Stat{mode: mode}} = File.lstat(candidate_file)
    assert Bitwise.band(mode, 0o077) == 0

    book = candidate_file |> Path.dirname() |> Path.dirname()

    refute book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".replace-"))
    refute book |> Path.join(".replace-in-progress") |> File.exists?()
  end

  test "the callback receives the validated candidate and a book-level temporary", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    book = candidate_file |> Path.dirname() |> Path.dirname()
    test_pid = self()

    produce = fn candidate, temporary ->
      send(test_pid, {:produce_paths, candidate, temporary})
      File.write!(temporary, "remuxed candidate")
    end

    assert :ok = Storage.replace_candidate(attempt, produce, root: storage_root)

    assert_received {:produce_paths, candidate, temporary}
    assert candidate == candidate_file
    assert Path.dirname(temporary) == book

    assert Regex.match?(
             ~r/^\.replace-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.mp3$/,
             Path.basename(temporary)
           )
  end

  test "the marker is present inside the callback and absent afterwards", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    book = candidate_file |> Path.dirname() |> Path.dirname()
    test_pid = self()

    produce = fn _candidate, temporary ->
      send(
        test_pid,
        {:marker_present, book |> Path.join(".replace-in-progress") |> File.exists?()}
      )

      File.write!(temporary, "remuxed candidate")
    end

    assert :ok = Storage.replace_candidate(attempt, produce, root: storage_root)

    assert_received {:marker_present, true}
    refute book |> Path.join(".replace-in-progress") |> File.exists?()
  end

  test "a callback error leaves the candidate byte-identical and cleans up", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)
    book = candidate_file |> Path.dirname() |> Path.dirname()

    produce = fn _candidate, temporary ->
      File.write!(temporary, "never verified")
      {:error, :cover_embed_failed}
    end

    assert {:error, :cover_embed_failed} =
             Storage.replace_candidate(attempt, produce, root: storage_root)

    assert File.read!(candidate_file) == original_bytes
    refute book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".replace-"))
    refute book |> Path.join(".replace-in-progress") |> File.exists?()
  end

  test "an invalid callback result leaves the candidate byte-identical", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)

    assert {:error, :replacement_failed} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary ->
                 File.write!(temporary, "never verified")
                 :unexpected
               end,
               root: storage_root
             )

    assert File.read!(candidate_file) == original_bytes
  end

  test "a callback success without its temporary fails the replacement", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)

    assert {:error, :replacement_failed} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, _temporary -> :ok end,
               root: storage_root
             )

    assert File.read!(candidate_file) == original_bytes
  end

  test "a foreign book directory is refused without writes", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)
    book = candidate_file |> Path.dirname() |> Path.dirname()

    book |> Path.join(".sound-shelf-owner") |> File.rm!()

    assert {:error, :not_owned} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert File.read!(candidate_file) == original_bytes
    refute book |> File.ls!() |> Enum.any?(&String.starts_with?(&1, ".replace-"))
  end

  test "a symlinked candidate is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)

    outside = Path.join(root, "outside.mp3")
    File.write!(outside, "foreign")
    File.rm!(candidate_file)
    File.ln_s!(outside, candidate_file)

    assert {:error, :unsafe_file} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert File.read!(candidate_file) == "foreign"
    assert original_bytes != "foreign"
  end

  test "a malformed attempt reference is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, _candidate_file} = allocate(storage_root, root)

    malformed = %CandidateAttempt{
      source: attempt.source,
      attempt_directory: attempt.attempt_directory,
      candidate_reference: attempt.attempt_directory <> "/not-a-candidate.mp3"
    }

    assert {:error, :invalid_reference} =
             Storage.replace_candidate(
               malformed,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )
  end

  test "a malformed attempt directory is refused even with a valid candidate reference",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)

    malformed = %CandidateAttempt{
      source: attempt.source,
      attempt_directory: "not-an-attempt-directory",
      candidate_reference: attempt.candidate_reference
    }

    assert {:error, :invalid_reference} =
             Storage.replace_candidate(
               malformed,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert File.read!(candidate_file) == original_bytes
  end

  test "a mismatched attempt directory is refused even when it is strict-shaped",
       %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    original_bytes = File.read!(candidate_file)

    # The attempt directory is well-formed and strict but not the directory
    # the candidate reference implies: the descriptor's two relative values
    # disagree, so it can never be accepted.
    mismatched_directory =
      attempt.attempt_directory
      |> Path.dirname()
      |> Path.join(".attempt-" <> Ash.UUIDv7.generate())

    mismatched = %CandidateAttempt{
      source: attempt.source,
      attempt_directory: mismatched_directory,
      candidate_reference: attempt.candidate_reference
    }

    assert {:error, :invalid_reference} =
             Storage.replace_candidate(
               mismatched,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert File.read!(candidate_file) == original_bytes
  end

  test "a missing attempt directory is refused", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)

    candidate_file
    |> Path.dirname()
    |> then(fn attempt_dir ->
      File.rm!(candidate_file)
      File.rmdir!(attempt_dir)
    end)

    assert {:error, reason} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root
             )

    assert reason in [:unsafe_directory, :unsafe_file]
  end

  test "a failed sync after the rename is the distinct post-replacement outcome", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)

    # The first post-rename directory sync — the attempt directory carrying
    # the replaced candidate — fails. The replacement already happened, so
    # the outcome is distinct from a pre-replacement failure.
    sync_fun = counting_sync_fun(fail_at: 1)

    assert {:error, :post_replace_sync_failed} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(candidate_file) == "remuxed candidate"
  end

  test "a failed book sync after the rename is the distinct post-replacement outcome", %{
    tmp_dir: root
  } do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)

    sync_fun = counting_sync_fun(fail_at: 2)

    assert {:error, :post_replace_sync_failed} =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    assert File.read!(candidate_file) == "remuxed candidate"
  end

  test "both changed directories are synced after the rename", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    {attempt, candidate_file} = allocate(storage_root, root)
    attempt_dir = Path.dirname(candidate_file)
    book = Path.dirname(attempt_dir)
    test_pid = self()

    sync_fun = fn path ->
      send(test_pid, {:synced, path})
      :ok
    end

    assert :ok =
             Storage.replace_candidate(
               attempt,
               fn _candidate, temporary -> File.write!(temporary, "remuxed candidate") end,
               root: storage_root,
               sync_directory_fun: sync_fun
             )

    # The attempt directory carrying the replaced candidate is synced
    # before the book directory that carried the consumed temporary.
    assert_received {:synced, first_path}
    assert_received {:synced, second_path}
    assert first_path == attempt_dir
    assert second_path == book
  end

  # Allocates one real candidate attempt through the owned storage and
  # writes the candidate the replacement operates on, hardened private the
  # way the encode leaves it.
  defp allocate(storage_root, root) do
    fixture = MediaFixtures.audio(root, "mp3", "libmp3lame")
    reference = stage!(storage_root, fixture, "book.mp3")

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, "original candidate")
    File.chmod!(attempt.candidate_path, 0o600)

    {attempt, attempt.candidate_path}
  end

  # A counting injected directory sync. The replacement runs synchronously
  # in the test process, so the count lives in the process dictionary.
  # `fail_at` makes the invocation with that number report a sync failure.
  defp counting_sync_fun(options) do
    fail_at = Keyword.get(options, :fail_at)

    fn _path ->
      count = Process.get(:sync_count, 0) + 1
      Process.put(:sync_count, count)

      if count == fail_at do
        {:error, :sync_failed}
      else
        :ok
      end
    end
  end
end
