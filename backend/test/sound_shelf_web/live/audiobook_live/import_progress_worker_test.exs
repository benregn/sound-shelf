defmodule SoundShelfWeb.AudiobookLive.ImportProgressWorkerTest do
  @moduledoc """
  The detail projection while a real import worker is held inside candidate
  verification. This joins the worker checkpoint behavior to the page without
  replacing either side's own tests.
  """

  use SoundShelfWeb.ConnCase, async: false

  import Ecto.Query
  import PhoenixTest

  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  setup %{conn: conn} do
    {:ok, conn: PhoenixTest.put_endpoint(conn, SoundShelfWeb.Endpoint)}
  end

  test "a refused candidate-check checkpoint leaves the encoding observation visible while verification runs",
       %{conn: conn, tmp_dir: tmp_dir} do
    storage_root = Path.join(tmp_dir, "storage")
    paused = Path.join(tmp_dir, "verification-paused")
    release = Path.join(tmp_dir, "verification-release")
    source = MediaFixtures.mono_mp3(tmp_dir)
    {audiobook, _reference} = accept_upload(tmp_dir, storage_root, source)
    job = committed_job(audiobook.id)
    job = claim_job(job)

    writer = fn record, stage, identity ->
      if stage == :checking_candidate do
        {:error, :refused}
      else
        write_checkpoint(record, stage, identity)
      end
    end

    parent = self()

    worker =
      spawn(fn ->
        send(
          parent,
          {:worker_result,
           ImportWorker.perform(job,
             root: storage_root,
             checkpoint_writer: writer,
             media_opts: [executable: pausing_executable(tmp_dir, paused, release)]
           )}
        )
      end)

    Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), worker)

    try do
      wait_for_path(paused)

      conn
      |> visit("/audiobooks/#{audiobook.id}")
      |> assert_has("#import-status", text: "Working")
      |> assert_has("#import-status", text: "Last recorded stage: Preparing audio")
      |> assert_has("#import-milestones", text: "Done: Upload staged")
      |> assert_has("#import-milestones", text: "Done: Source checked and measured")
      |> assert_has("#import-progress-time")
      |> refute_has("#import-status", text: "Checking prepared audio now")

      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/audiobooks")
      |> assert_has(".cinder-list", text: "Working")
      |> refute_has(".cinder-list", text: "Last recorded stage")
      |> refute_has(".cinder-list", text: "Preparing audio")

      # A fresh read renders exactly the same bounded observation.
      build_conn()
      |> PhoenixTest.put_endpoint(SoundShelfWeb.Endpoint)
      |> visit("/audiobooks/#{audiobook.id}")
      |> assert_has("#import-status", text: "Working")
      |> assert_has("#import-status", text: "Last recorded stage: Preparing audio")
      |> assert_has("#import-milestones", text: "Done: Source checked and measured")
      |> refute_has("#import-status", text: "Checking prepared audio now")
    after
      File.touch(release)
    end

    assert_receive {:worker_result, :ok}, 30_000

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.import_stage["stage"] == "checking_published"
    assert ready.import_finished_at != nil
  end

  defp write_checkpoint(record, stage, identity) do
    with {:ok, _record} <-
           Library.record_import_stage(record, %{}, private_arguments: Map.put(identity, :stage, stage)) do
      :ok
    end
  end

  defp accept_upload(tmp_dir, storage_root, fixture) do
    upload = Path.join(tmp_dir, "upload.mp3")
    File.cp!(fixture, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: "book.mp3"},
               %{author: "A. Writer", title: "The Long Book"},
               root: storage_root
             )

    File.rm!(upload)

    assert {:ok, audiobook} =
             Library.accept_upload(%{title: "The Long Book", author: "A. Writer"},
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    {audiobook, reference}
  end

  defp committed_job(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.one!()
  end

  defp claim_job(job) do
    attempted_at = DateTime.utc_now(:microsecond)

    Oban.Job
    |> where([row], row.id == ^job.id)
    |> Repo.update_all(set: [state: "executing", attempt: 1, attempted_at: attempted_at])

    %{job | state: "executing", attempt: 1, attempted_at: attempted_at}
  end

  # The wrapper pauses the real decode-and-measure verification of the new
  # candidate. Publication verification reads the master path instead, so it
  # is not paused again.
  defp pausing_executable(root, paused, release) do
    path = Path.join(root, "pausing-ffmpeg")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "stage=other",
      "input=''",
      "previous=''",
      ~s|for arg in "$@"; do|,
      ~s|  case "$arg" in -xerror) stage=verification ;; esac|,
      ~s|  if [ "$previous" = "-i" ]; then input="$arg"; fi|,
      ~s|  previous="$arg"|,
      "done",
      ~s|case "$input" in */.attempt-*/candidate.*)|,
      ~s|  if [ "$stage" = "verification" ]; then|,
      ~s|    touch '#{paused}'|,
      ~s|    while [ ! -f '#{release}' ]; do sleep 0.05; done|,
      "  fi ;;",
      "esac",
      ~s|exec '#{real}' "$@"|
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end

  defp wait_for_path(path, attempts \\ 200)

  defp wait_for_path(_path, 0), do: raise("timed out waiting for a file")

  defp wait_for_path(path, attempts) do
    if File.exists?(path) do
      :ok
    else
      Process.sleep(10)
      wait_for_path(path, attempts - 1)
    end
  end
end
