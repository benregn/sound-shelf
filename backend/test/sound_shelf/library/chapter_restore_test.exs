defmodule SoundShelf.Library.ChapterRestoreTest do
  @moduledoc """
  The original-file restore of one saved audiobook: its start, its durable
  job, the editable draft it returns to and the recovery of an interrupted
  replacement.
  """

  use SoundShelf.DataCase, async: true

  import Ecto.Query
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "restore returns the byte-identical original, reopens editing and the next save relocks it",
       %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    original_bytes = File.read!(master_file)
    {:ok, mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    chaptered_bytes = File.read!(master_file)
    refute chaptered_bytes == original_bytes
    backup_file = sole_backup(master_file)
    assert File.read!(backup_file) == original_bytes
    assert {:ok, %{outcome: :available}} = restore_status(ready, storage_root)

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)
    assert [job] = write_jobs(ready)
    assert job.args == %{"audiobook_id" => ready.id, "operation" => "restore"}

    assert :ok = perform_restore(ready, storage_root)
    finish_jobs(ready)

    # The restore consumed the backup and put the untouched original back at
    # the master path. Nothing about the saved marks was deleted.
    assert File.read!(master_file) == original_bytes
    assert probe_chapters(master_file) == []
    refute File.exists?(backup_file)
    assert {:ok, %{outcome: :no_backup}} = restore_status(ready, storage_root)
    assert [%{position_ms: 5_000}] = Library.list_chapter_marks!(ready.id)

    # With the master chapterless again the same marks are editable: the old
    # mark can go and a new one can take its place.
    assert :ok =
             Library.unmark_chapter(mark, private_arguments: %{storage_root: storage_root})

    assert {:ok, _new_mark} = mark(ready, storage_root, 7_000)

    # The next save is an ordinary save again: it writes the edited draft and
    # the embedded chapters relock the review.
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    assert [%{start: start, title: "Chapter 1"}] = probe_chapters(master_file)
    assert_in_delta start, 7.0, 0.001

    assert {:error, error} = mark(ready, storage_root, 9_000)
    assert error_message(error) =~ "embedded chapters"
  end

  test "a fresh restore of a chapterless draft is refused as not saved", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)

    assert {:ok, %{outcome: :not_saved}} = restore(ready, storage_root)
    assert write_jobs(ready) == []
  end

  test "a backup that itself carries chapters is refused as chapters exist", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    chaptered_master = File.read!(master_file)
    backup_file = sole_backup(master_file)
    write_chapters_into!(root, backup_file)
    assert probe_chapters(backup_file) != []

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)

    # The backup is not the original the write preserved: it carries
    # chapters of its own, so the restore refuses it with the restore's own
    # refusal instead of renaming it over the master. Nothing is consumed.
    assert {:error, :chapters_exist} = perform_restore(ready, storage_root)

    finish_jobs(ready)
    assert File.read!(master_file) == chaptered_master
    assert File.exists?(backup_file)
  end

  test "a chaptered backup is refused as chapters exist even when its tags also differ", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    backup_file = sole_backup(master_file)
    write_chapters_into!(root, backup_file, metadata: ["artist", "Foreign"])
    assert probe_chapters(backup_file) != []

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)

    # The chapters decide before any tag comparison: a backup that carries
    # chapters is foreign whatever else is wrong with it, and the refusal is
    # the restore's own chapters_exist, exactly the precedence the restore
    # verification always kept.
    assert {:error, :chapters_exist} = perform_restore(ready, storage_root)

    finish_jobs(ready)
    assert File.exists?(backup_file)
  end

  test "a saved book without a backup refuses the restore and starts no job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    master_file |> sole_backup() |> File.rm!()

    assert {:ok, %{outcome: :no_backup}} = restore_status(ready, storage_root)
    assert {:ok, %{outcome: :no_backup}} = restore(ready, storage_root)
    assert write_jobs(ready) == []
  end

  test "a backup removed by the thirty-day sweep is permanently unavailable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    backup_file = sole_backup(master_file)
    aged_backup = age_backup_name(backup_file, 31)
    File.rename!(backup_file, aged_backup)

    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(aged_backup)

    assert {:ok, %{outcome: :no_backup}} = restore_status(ready, storage_root)
    assert {:ok, %{outcome: :no_backup}} = restore(ready, storage_root)
    assert write_jobs(ready) == []
  end

  test "a retry after the restore replacement finishes from the file without rewriting", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    original_bytes = File.read!(master_file)
    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)
    backup_file = sole_backup(master_file)

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)

    Process.put(:sync_count, 0)

    # The third directory sync is the first post-rename sync. The restore
    # already happened, so the attempt is an error even though the master is
    # restored: the queue retries instead of guessing.
    sync_fun = fn _path ->
      count = Process.get(:sync_count, 0) + 1
      Process.put(:sync_count, count)
      if count == 3, do: {:error, :sync_failed}, else: :ok
    end

    assert {:error, :post_replace_sync_failed} =
             perform_restore(ready, storage_root, 1, sync_directory_fun: sync_fun)

    assert File.read!(master_file) == original_bytes
    refute File.exists?(backup_file)

    # The retry probes the actual file. Its chapters are already gone, so
    # the interrupted restore is finished and no backup or rewrite is needed.
    assert :ok = perform_restore(ready, storage_root, 2)
    assert File.read!(master_file) == original_bytes
    assert probe_chapters(master_file) == []
  end

  test "a sweep after acceptance cannot delete the original before the restore worker runs", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    original_bytes = File.read!(master_file)
    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    backup_file = sole_backup(master_file)
    backups = Path.dirname(backup_file)
    expired_backup = age_backup_name(backup_file, 31)
    File.rename!(backup_file, expired_backup)

    # Acceptance itself claims the original. The real monthly sweep may now
    # remove the expired backup name before the worker starts, but the fresh
    # claim keeps the inode the worker restores through.
    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)
    assert {:ok, 1} = Storage.sweep_chapter_backups(root: storage_root)
    refute File.exists?(expired_backup)
    assert [accepted_claim] = File.ls!(backups)
    assert String.starts_with?(accepted_claim, ".restore-")

    assert :ok = perform_restore(ready, storage_root)
    finish_jobs(ready)

    assert File.read!(master_file) == original_bytes
    assert probe_chapters(master_file) == []
    assert File.ls!(backups) == []
  end

  test "an owned but unprobeable master is a retriable master unavailability", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    File.write!(master_file, "these bytes are not a media file at all")

    assert {:error, :master_unavailable} = perform_restore(ready, storage_root)
  end

  test "a backup swept before the restore job runs discards the job without touching the master",
       %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
      ready_book(root)

    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    chaptered_bytes = File.read!(master_file)
    master_file |> sole_backup() |> File.rm!()

    assert {:discard, :no_backup} = perform_restore(ready, storage_root)
    assert File.read!(master_file) == chaptered_bytes
  end

  test "chapter_write_state projects the restore operation and terminal outcome", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)
    {:ok, _mark} = mark(ready, storage_root, 5_000)
    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)
    [job] = write_jobs(ready)

    {:ok, active} = Library.chapter_write_state(ready.id)
    assert active.job_id == job.id
    assert active.active_operation == :restore
    assert active.active_phase == :queued
    assert active.terminal_operation == nil
    assert active.terminal_outcome == nil

    job
    |> Ecto.Changeset.change(state: "completed")
    |> Repo.update!()

    {:ok, completed} = Library.chapter_write_state(ready.id)
    assert completed.job_id == job.id
    assert completed.active_operation == nil
    assert completed.terminal_operation == :restore
    assert completed.terminal_outcome == :completed
    assert completed.terminal_failure == nil
  end

  test "save and restore exclude each other through the same per-book job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_book(root)
    {:ok, _mark} = mark(ready, storage_root, 5_000)

    assert {:ok, %{outcome: :started}} = save(ready, storage_root)
    assert {:ok, %{outcome: :saving}} = restore(ready, storage_root)
    assert [job] = write_jobs(ready)
    assert job.args == %{"audiobook_id" => ready.id}

    assert :ok = perform_write(ready, storage_root)
    finish_jobs(ready)

    assert {:ok, %{outcome: :started}} = restore(ready, storage_root)
    assert {:ok, %{outcome: :saving}} = save(ready, storage_root)

    assert [job] = write_jobs(ready)
    assert job.args == %{"audiobook_id" => ready.id, "operation" => "restore"}
  end

  test "the per-book uniqueness key ignores the operation", %{tmp_dir: root} do
    %{ready: ready} = ready_book(root)

    assert {:ok, write_job} =
             %{"audiobook_id" => ready.id}
             |> ChapterWriteWorker.new()
             |> Oban.insert()

    refute write_job.conflict?

    assert {:ok, restore_job} =
             %{
               "audiobook_id" => ready.id,
               "operation" => "restore"
             }
             |> ChapterWriteWorker.new()
             |> Oban.insert()

    assert restore_job.conflict?
  end

  test "unknown restore job arguments are an error, never a crash", %{tmp_dir: root} do
    assert {:error, :invalid_arguments} =
             ChapterWriteWorker.perform(
               %Oban.Job{
                 args: %{"audiobook_id" => Ash.UUIDv7.generate(), "operation" => "unknown"}
               },
               root: root
             )
  end

  defp ready_book(root) do
    storage_root = Path.join(root, "storage")
    input_root = Path.join(root, "input")
    File.mkdir!(input_root)

    input = MediaFixtures.mono_mp3(input_root, "mono.mp3")
    ready_audiobook(storage_root, input)
  end

  # The trusted per-call storage root is private input of the actions.
  defp save(audiobook, storage_root) do
    Library.save_chapters(audiobook.id, private_arguments: %{storage_root: storage_root})
  end

  defp restore(audiobook, storage_root) do
    Library.restore_original(audiobook.id, private_arguments: %{storage_root: storage_root})
  end

  defp restore_status(audiobook, storage_root) do
    Library.restore_original_status(audiobook.id,
      private_arguments: %{storage_root: storage_root}
    )
  end

  defp mark(audiobook, storage_root, position_ms) do
    Library.mark_chapter(audiobook.id, %{position_ms: position_ms}, private_arguments: %{storage_root: storage_root})
  end

  defp perform_write(audiobook, storage_root) do
    ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => audiobook.id}},
      root: storage_root
    )
  end

  defp perform_restore(audiobook, storage_root) do
    perform_restore(audiobook, storage_root, 1, [])
  end

  defp perform_restore(audiobook, storage_root, attempt) do
    perform_restore(audiobook, storage_root, attempt, [])
  end

  defp perform_restore(audiobook, storage_root, attempt, opts) do
    ChapterWriteWorker.perform(
      %Oban.Job{
        args: %{"audiobook_id" => audiobook.id, "operation" => "restore"},
        attempt: attempt
      },
      [root: storage_root] ++ opts
    )
  end

  defp write_jobs(audiobook) do
    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id,
        order_by: [asc: job.id]
      )

    Repo.all(query)
  end

  # Manual testing never picks jobs up, so completion is written directly.
  defp finish_jobs(audiobook) do
    for job <- write_jobs(audiobook) do
      Repo.delete!(job)
    end
  end

  defp sole_backup(master_file) do
    backup_directory = master_file |> Path.dirname() |> Path.join(".pre-chapters")
    assert [backup] = File.ls!(backup_directory)
    Path.join(backup_directory, backup)
  end

  # Writes chapters into a real audio file by stream copy, so its compressed
  # audio, its tags and its artwork stay byte-identical and only the chapter
  # metadata is gained — exactly the corruption a foreign backup carries. A
  # metadata override rewrites one supported tag in the same copy, so the
  # file can carry a second corruption beside the chapters.
  defp write_chapters_into!(root, path, opts \\ []) do
    metadata = Path.join(root, "backup-chapters-#{Path.basename(path)}.txt")

    File.write!(metadata, """
    ;FFMETADATA1
    [CHAPTER]
    TIMEBASE=1/1000
    START=0
    END=1000
    title=Opening
    """)

    chaptered = path <> ".chaptered"
    ffmpeg = System.find_executable("ffmpeg")

    metadata_override =
      case Keyword.get(opts, :metadata) do
        [key, value] -> ["-metadata", "#{key}=#{value}"]
        _none -> []
      end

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
          "mp3",
          "-i",
          path,
          "-f",
          "ffmetadata",
          "-i",
          metadata,
          "-map",
          "0",
          "-c",
          "copy",
          "-map_metadata",
          "0",
          "-map_chapters",
          "1"
        ] ++ metadata_override ++ ["-f", "mp3", chaptered],
        stderr_to_stdout: true
      )

    contents = File.read!(chaptered)
    File.write!(path, contents)
    File.rm!(chaptered)
  end

  defp age_backup_name(path, days) do
    timestamp =
      DateTime.utc_now()
      |> DateTime.shift(day: -days)
      |> Calendar.strftime("%Y%m%dT%H%M%SZ")

    aged_name =
      path
      |> Path.basename()
      |> String.replace(~r/\.pre-chapters-\d{8}T\d{6}Z/, ".pre-chapters-#{timestamp}")

    path
    |> Path.dirname()
    |> Path.join(aged_name)
  end

  defp probe_chapters(master_file) do
    {:ok, media} = Audio.probe(master_file)

    Enum.flat_map(media.chapters, fn chapter ->
      with %{"start_time" => start, "tags" => %{"title" => title}} <- chapter,
           {start, ""} <- Float.parse(start) do
        [%{start: start, title: title}]
      else
        _unsupported -> []
      end
    end)
  end

  defp error_message(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, " ", &one_message/1)
  end

  defp error_message(error), do: inspect(error)

  defp one_message(%{message: message}) when is_binary(message), do: message
  defp one_message(error), do: Exception.message(error)
end
