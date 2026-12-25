defmodule SoundShelf.Library.ChapterSaveTest do
  @moduledoc """
  The chapter write of one audiobook: its start, its job and its freeze.

  `save_chapters` starts the unique write job of an eligible marked book and
  refuses every truth that refuses the write with a fixed outcome. The
  worker writes the frozen draft into the owned master, finishes without
  rewriting when the chapters are already written and never rewrites other
  chapters. While the queue owns the job the draft is frozen: marking and
  unmarking are refused.
  """

  use SoundShelf.DataCase, async: true

  import Ecto.Query
  import SoundShelf.Generator
  import SoundShelf.ReadyBookHelpers

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  describe "chapter_write_plan/2" do
    test "the write-plan action remains the media derivation's Ash seam" do
      positions_ms = [9_000, 1_500, 5_000]

      for codec <- ["mp3", "aac"] do
        assert Library.chapter_write_plan!(positions_ms, codec) ==
                 Media.chapter_plan(positions_ms, codec)
      end
    end
  end

  describe "chapter_write_state/1" do
    test "projects the latest job's display phase and terminal outcome", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)

      {:ok, empty} = Library.chapter_write_state(ready.id)
      assert empty.job_id == nil
      assert empty.active_operation == nil
      assert empty.active_phase == nil
      assert empty.terminal_operation == nil
      assert empty.terminal_outcome == nil

      assert {:ok, %{outcome: :started}} = save(ready, storage_root)
      [job] = write_jobs(ready)

      for {database_state, phase} <- [
            {"available", :queued},
            {"scheduled", :queued},
            {"executing", :running},
            {"retryable", :waiting_to_retry},
            {"suspended", :paused}
          ] do
        set_job_state(job, database_state)
        {:ok, state} = Library.chapter_write_state(ready.id)

        assert state.job_id == job.id
        assert state.active_operation == :write
        assert state.active_phase == phase
        assert state.terminal_operation == nil
        assert state.terminal_outcome == nil
      end

      set_job_state(job, "completed")
      {:ok, completed} = Library.chapter_write_state(ready.id)
      assert completed.job_id == job.id
      assert completed.active_operation == nil
      assert completed.active_phase == nil
      assert completed.terminal_operation == :write
      assert completed.terminal_outcome == :completed
      assert completed.terminal_failure == nil

      set_job_state(job, "cancelled")
      {:ok, cancelled} = Library.chapter_write_state(ready.id)
      assert cancelled.terminal_operation == :write
      assert cancelled.terminal_outcome == :cancelled
      assert cancelled.terminal_write_id == job.id

      set_job_state(job, "discarded")
      {:ok, discarded} = Library.chapter_write_state(ready.id)
      assert discarded.terminal_operation == :write
      assert discarded.terminal_outcome == :discarded
      assert discarded.terminal_failure == :write
      assert discarded.terminal_write_id == job.id
    end
  end

  describe "save_chapters" do
    test "an eligible marked book starts its write job", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)

      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      assert [job] = write_jobs(ready)
      assert job.queue == "chapters"
      assert job.args == %{"audiobook_id" => ready.id}
    end

    test "a book without marks has nothing to save", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)

      assert {:ok, %{outcome: :no_marks}} = save(ready, storage_root)
      assert write_jobs(ready) == []
    end

    test "an unknown audiobook is not found", %{tmp_dir: root} do
      %{storage_root: storage_root} = ready_book(root)

      assert {:ok, %{outcome: :not_found}} =
               Library.save_chapters(Ash.UUIDv7.generate(),
                 private_arguments: %{storage_root: storage_root}
               )
    end

    test "a processing audiobook is not ready", %{tmp_dir: root} do
      %{storage_root: storage_root} = ready_book(root)
      processing = generate(audiobook())

      assert {:ok, %{outcome: outcome}} =
               Library.save_chapters(processing.id,
                 private_arguments: %{storage_root: storage_root}
               )

      assert outcome in [:not_ready, :not_found, :no_marks]
    end

    test "a master with embedded chapters is refused", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, master_path: master_path} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)

      # A first write embeds the chapters; a second save is the embedded
      # refusal, not a rewrite.
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)
      assert :ok = perform(ready, storage_root)
      finish_job(ready)

      assert {:ok, %{outcome: :embedded_chapters}} = save(ready, storage_root)
      assert [_one] = probe_chapters(Path.join(storage_root, master_path))
    end

    test "a second save is refused while the write is in flight", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)

      assert {:ok, %{outcome: :started}} = save(ready, storage_root)
      assert {:ok, %{outcome: :saving}} = save(ready, storage_root)

      assert [_one] = write_jobs(ready)
    end

    test "a concurrent mark cannot commit after the save froze its draft", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 5_000)
      parent = self()

      marker =
        spawn_allowed(fn ->
          Process.put(
            {SoundShelf.Library.ChapterMark.Changes.ValidateMarkablePosition, :after_probe},
            fn ->
              send(parent, :mark_ready)

              receive do
                :continue_mark -> :ok
              after
                5_000 -> :ok
              end
            end
          )

          send(parent, {:mark_result, mark(ready, storage_root, 7_000)})
        end)

      assert_receive :mark_ready, 5_000

      saver =
        spawn_allowed(fn ->
          Process.put({SoundShelf.Library.Audiobook.Actions.SaveChapters, :locked_save}, fn ->
            send(parent, :save_locked)

            receive do
              :release_save -> :ok
            after
              5_000 -> :ok
            end
          end)

          send(parent, {:save_result, save(ready, storage_root)})
        end)

      assert_receive :save_locked, 5_000
      send(marker, :continue_mark)
      send(saver, :release_save)

      assert_receive {:save_result, save_result}, 5_000
      assert {:ok, %{outcome: :started}} = save_result
      assert_receive {:mark_result, mark_result}, 5_000
      assert {:error, error} = mark_result
      assert error_message(error) =~ "being saved"
      assert [%{position_ms: 5_000}] = Library.list_chapter_marks!(ready.id)

      # The race is closed for the interrupted replacement too: the retry
      # compares the file with the same draft the save read inside the lock,
      # not with a mark that slipped in afterwards.
      Process.put(:sync_count, 0)

      sync_fun = fn _path ->
        count = Process.get(:sync_count, 0) + 1
        Process.put(:sync_count, count)
        if count == 3, do: {:error, :sync_failed}, else: :ok
      end

      assert {:error, :post_replace_sync_failed} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      assert :ok = perform(ready, storage_root)
      assert [%{start: start, title: "Chapter 1"}] = probe_chapters(master_file)
      assert_in_delta start, 5.0, 0.001

      wait_for_exit(saver)
      wait_for_exit(marker)
    end

    test "a paused mark re-probes the chaptered master of a terminally failed write", %{
      tmp_dir: root
    } do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 5_000)
      parent = self()

      marker =
        spawn_allowed(fn ->
          Process.put(
            {SoundShelf.Library.ChapterMark.Changes.ValidateMarkablePosition, :after_probe},
            fn ->
              send(parent, :mark_probe_paused)

              receive do
                :continue_mark -> :ok
              after
                5_000 -> :ok
              end
            end
          )

          send(parent, {:mark_result, mark(ready, storage_root, 7_000)})
        end)

      assert_receive :mark_probe_paused, 5_000
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      Process.put(:sync_count, 0)

      sync_fun = fn _path ->
        count = Process.get(:sync_count, 0) + 1
        Process.put(:sync_count, count)
        if count == 3, do: {:error, :sync_failed}, else: :ok
      end

      assert {:error, :post_replace_sync_failed} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      assert [_one_chapter] = probe_chapters(master_file)
      discard_write_job(ready)

      send(marker, :continue_mark)

      assert_receive {:mark_result, mark_result}, 5_000
      assert {:error, error} = mark_result
      assert error_message(error) =~ "embedded chapters"
      assert [%{position_ms: 5_000}] = Library.list_chapter_marks!(ready.id)

      wait_for_exit(marker)
    end

    test "a paused unmark re-probes the chaptered master of a terminally failed write", %{
      tmp_dir: root
    } do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, first} = mark(ready, storage_root, 5_000)
      {:ok, _second} = mark(ready, storage_root, 7_000)
      parent = self()

      unmarker =
        spawn_allowed(fn ->
          Process.put(
            {SoundShelf.Library.ChapterMark.Changes.ValidateUnmarkableBook, :after_probe},
            fn ->
              send(parent, :unmark_probe_paused)

              receive do
                :continue_unmark -> :ok
              after
                5_000 -> :ok
              end
            end
          )

          send(
            parent,
            {:unmark_result, Library.unmark_chapter(first, private_arguments: %{storage_root: storage_root})}
          )
        end)

      assert_receive :unmark_probe_paused, 5_000
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      Process.put(:sync_count, 0)

      sync_fun = fn _path ->
        count = Process.get(:sync_count, 0) + 1
        Process.put(:sync_count, count)
        if count == 3, do: {:error, :sync_failed}, else: :ok
      end

      assert {:error, :post_replace_sync_failed} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root,
                 sync_directory_fun: sync_fun
               )

      assert [_first, _second] = probe_chapters(master_file)
      discard_write_job(ready)

      send(unmarker, :continue_unmark)

      assert_receive {:unmark_result, unmark_result}, 5_000
      assert {:error, error} = unmark_result
      assert error_message(error) =~ "embedded chapters"

      assert [%{position_ms: 5_000}, %{position_ms: 7_000}] =
               Library.list_chapter_marks!(ready.id)

      wait_for_exit(unmarker)
    end

    test "a concurrent unmark cannot commit after the save froze its draft", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, first} = mark(ready, storage_root, 5_000)
      {:ok, _second} = mark(ready, storage_root, 7_000)
      parent = self()

      unmarker =
        spawn_allowed(fn ->
          Process.put(
            {SoundShelf.Library.ChapterMark.Changes.ValidateUnmarkableBook, :after_probe},
            fn ->
              send(parent, :unmark_ready)

              receive do
                :continue_unmark -> :ok
              after
                5_000 -> :ok
              end
            end
          )

          send(
            parent,
            {:unmark_result, Library.unmark_chapter(first, private_arguments: %{storage_root: storage_root})}
          )
        end)

      assert_receive :unmark_ready, 5_000

      saver =
        spawn_allowed(fn ->
          Process.put({SoundShelf.Library.Audiobook.Actions.SaveChapters, :locked_save}, fn ->
            send(parent, :save_locked)

            receive do
              :release_save -> :ok
            after
              5_000 -> :ok
            end
          end)

          send(parent, {:save_result, save(ready, storage_root)})
        end)

      assert_receive :save_locked, 5_000
      send(unmarker, :continue_unmark)
      send(saver, :release_save)

      assert_receive {:save_result, save_result}, 5_000
      assert {:ok, %{outcome: :started}} = save_result
      assert_receive {:unmark_result, unmark_result}, 5_000
      assert {:error, error} = unmark_result
      assert error_message(error) =~ "being saved"

      assert [%{position_ms: 5_000}, %{position_ms: 7_000}] =
               Library.list_chapter_marks!(ready.id)

      assert :ok = perform(ready, storage_root)
      assert [first_chapter, second_chapter] = probe_chapters(master_file)
      assert_in_delta first_chapter.start, 5.0, 0.001
      assert_in_delta second_chapter.start, 7.0, 0.001

      wait_for_exit(saver)
      wait_for_exit(unmarker)
    end
  end

  describe "the freeze" do
    test "marking is refused while the write is in flight", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      assert {:error, error} = mark(ready, storage_root, 7_000)
      assert error_message(error) =~ "being saved"
    end

    test "unmarking is refused while the write is in flight", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, mark} = mark(ready, storage_root, 5_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      assert {:error, error} =
               Library.unmark_chapter(mark, private_arguments: %{storage_root: storage_root})

      assert error_message(error) =~ "being saved"
    end

    test "a book without an active write is editable", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)

      assert {:ok, _mark} = mark(ready, storage_root, 5_000)
    end

    test "a terminally failed pre-replacement write leaves the chapterless draft editable", %{
      tmp_dir: root
    } do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)
      discard_write_job(ready)

      assert {:ok, _new_mark} = mark(ready, storage_root, 7_000)

      assert [%{position_ms: 5_000}, %{position_ms: 7_000}] =
               Library.list_chapter_marks!(ready.id)
    end
  end

  describe "the write job" do
    test "the worker writes the frozen draft into the master", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 0)
      {:ok, _mark} = mark(ready, storage_root, 5_000)
      {:ok, _mark} = mark(ready, storage_root, 9_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      original_bytes = File.read!(master_file)
      assert :ok = perform(ready, storage_root)

      # The master carries the marked chapters with their derived titles.
      assert [first, second, third] = probe_chapters(master_file)
      assert {first.title, second.title, third.title} == {"Chapter 1", "Chapter 2", "Chapter 3"}
      assert_in_delta first.start, 0.0, 0.001
      assert_in_delta second.start, 5.0, 0.001
      assert_in_delta third.start, 9.0, 0.001

      # The write was a remux, not a re-encode: the bytes changed but the
      # original is the book's backup.
      refute File.read!(master_file) == original_bytes
      backup_dir = master_file |> Path.dirname() |> Path.join(".pre-chapters")
      assert [backup] = File.ls!(backup_dir)
      assert backup_dir |> Path.join(backup) |> File.read!() == original_bytes
    end

    test "a retry after the replacement finishes without rewriting", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)

      assert :ok = perform(ready, storage_root)

      # The second attempt answers from the file itself: the chapters are
      # the pending write, so there is nothing left to do. The write path
      # would refuse the embedded chapters, so the success proves the retry
      # never rewrote.
      assert :ok = perform(ready, storage_root)
    end

    test "a master carrying other chapters is never rewritten", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)
      {:ok, _mark} = mark(ready, storage_root, 5_000)

      # Foreign chapters land in the master before the job runs: they are
      # not the pending write, so the job is discarded instead of rewriting.
      write_foreign_chapters(ready, storage_root)

      assert {:discard, :chapters_mismatch} = perform(ready, storage_root)
    end

    test "a book without marks is discarded, never retried forever", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root} = ready_book(root)

      assert {:discard, :no_marks} = perform(ready, storage_root)
    end

    test "an unknown audiobook is discarded, never retried forever", %{tmp_dir: root} do
      %{storage_root: storage_root} = ready_book(root)

      assert {:discard, :unknown_audiobook} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => Ash.UUIDv7.generate()}},
                 root: storage_root
               )
    end

    test "a processing audiobook is discarded as not ready", %{tmp_dir: root} do
      %{storage_root: storage_root} = ready_book(root)
      processing = generate(audiobook())

      assert {:discard, :not_ready} = perform(processing, storage_root)
    end

    test "a missing master is a retriable master unavailability", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 5_000)
      File.rm!(master_file)

      assert {:error, :master_unavailable} = perform(ready, storage_root)
    end

    test "an owned but unprobeable master is a retriable master unavailability", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 5_000)
      File.write!(master_file, "these bytes are not a media file at all")

      assert {:error, :master_unavailable} = perform(ready, storage_root)
    end

    test "a failed write keeps the original master byte-identical", %{tmp_dir: root} do
      %{ready: ready, storage_root: storage_root, absolute_master_path: master_file} =
        ready_book(root)

      {:ok, _mark} = mark(ready, storage_root, 5_000)
      original_bytes = File.read!(master_file)

      executable = SoundShelf.ChapterRemuxControl.write(root, "fail")

      assert {:error, _reason} =
               ChapterWriteWorker.perform(
                 %Oban.Job{args: %{"audiobook_id" => ready.id}},
                 root: storage_root,
                 executable: executable
               )

      assert File.read!(master_file) == original_bytes
    end

    test "invalid job arguments are an error, never a crash", %{tmp_dir: root} do
      assert {:error, :invalid_arguments} =
               ChapterWriteWorker.perform(%Oban.Job{args: %{}}, root: root)
    end

    test "an aac master writes its first chapter at zero", %{tmp_dir: root} do
      storage_root = Path.join(root, "storage")
      input_root = Path.join(root, "input")
      File.mkdir!(input_root)
      input = MediaFixtures.mono_m4a(input_root, "mono.m4a")
      %{ready: ready, master_path: master_path} = ready_audiobook(storage_root, input)

      # The first mark sits after zero; the container cannot carry it there,
      # so the file's first chapter starts at zero with the first mark's
      # title.
      {:ok, _mark} = mark(ready, storage_root, 3_000)
      {:ok, _mark} = mark(ready, storage_root, 8_000)
      assert {:ok, %{outcome: :started}} = save(ready, storage_root)
      assert :ok = perform(ready, storage_root)

      chapters = probe_chapters(Path.join(storage_root, master_path))
      assert Enum.map(chapters, & &1.title) == ["Chapter 1", "Chapter 2"]
      assert_in_delta Enum.at(chapters, 0).start, 0.0, 0.001
      assert_in_delta Enum.at(chapters, 1).start, 8.0, 0.001
    end
  end

  # Concurrent callers share the test transaction explicitly. Each caller
  # waits for its admission first, so the test never starts the action before
  # the sandbox allowance exists.
  defp spawn_allowed(fun) do
    pid =
      spawn(fn ->
        receive do
          :go -> fun.()
        end
      end)

    Ecto.Adapters.SQL.Sandbox.allow(SoundShelf.Repo, self(), pid)
    send(pid, :go)
    pid
  end

  defp wait_for_exit(pid) do
    reference = Process.monitor(pid)

    receive do
      {:DOWN, ^reference, :process, ^pid, _reason} -> :ok
    after
      1_000 -> flunk("a concurrent caller did not finish")
    end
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

  defp mark(audiobook, storage_root, position_ms) do
    Library.mark_chapter(audiobook.id, %{position_ms: position_ms}, private_arguments: %{storage_root: storage_root})
  end

  defp perform(audiobook, storage_root) do
    ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => audiobook.id}},
      root: storage_root
    )
  end

  # The write jobs the queue holds for the book, in insertion order.
  defp write_jobs(audiobook) do
    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id,
        order_by: [asc: job.id]
      )

    SoundShelf.Repo.all(query)
  end

  defp set_job_state(job, state) do
    job
    |> Ecto.Changeset.change(state: state)
    |> SoundShelf.Repo.update!()
  end

  # Manual performs do not run Oban's retry engine. Writing the terminal
  # state directly stands in for the attempts being exhausted after the
  # replacement.
  defp discard_write_job(audiobook) do
    for job <- write_jobs(audiobook) do
      job
      |> Ecto.Changeset.change(state: "discarded")
      |> SoundShelf.Repo.update!()
    end
  end

  # The active job is completed, so its uniqueness no longer blocks the
  # next save. Manual testing never picks jobs up, so the completion is
  # written directly.
  defp finish_job(audiobook) do
    for job <- write_jobs(audiobook) do
      SoundShelf.Repo.delete!(job)
    end
  end

  # The chapters of the master on disk, normalized to their titles and
  # starts. The probe reads the file itself, never a record.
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

  # Chapters that are not the pending write, embedded into the master before
  # the job runs: a save the book never made. The medium generates the same
  # "Chapter N" titles for every write, so the foreignness is the different
  # position plan itself.
  defp write_foreign_chapters(audiobook, storage_root) do
    reference = %SoundShelf.Storage.Master{
      audiobook_id: audiobook.id,
      storage_directory: audiobook.storage_directory,
      master_path: audiobook.master_path
    }

    assert {:ok, %{outcome: :written}} =
             Media.write_chapters(reference, [1_000], root: storage_root)
  end

  # The safe messages of an invalid error.
  defp error_message(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, " ", &one_message/1)
  end

  defp error_message(error), do: inspect(error)

  defp one_message(%{message: message}) when is_binary(message), do: message
  defp one_message(error), do: Exception.message(error)
end
