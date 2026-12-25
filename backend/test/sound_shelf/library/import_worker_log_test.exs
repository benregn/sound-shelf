defmodule SoundShelf.Library.ImportWorkerLogTest do
  @moduledoc """
  Log-capturing import worker tests.

  `capture_log` mutes the default `:logger` handler and receives every log
  message in the VM while it runs, so these tests run serially
  (`async: false`) in their own module: a capture inside an async module
  would see other tests' messages and hide their output. Non-capturing
  worker tests stay in `SoundShelf.Library.ImportWorkerTest`.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  setup %{tmp_dir: tmp_dir} do
    Req.Test.verify_on_exit!()
    %{storage_root: Path.join(tmp_dir, "storage")}
  end

  test "keeps the source reference when the cleanup is refused", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    # An unexpected file keeps the source attempt directory from becoming
    # empty, so the targeted cleanup cannot remove it.
    stray = Path.join([storage_root, Path.dirname(reference.source_path), "stray.txt"])
    File.write!(stray, "stray")

    log =
      capture_log(fn ->
        assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)
      end)

    # the refused cleanup is bounded and the job stays successful
    assert log =~ "import_source_cleanup_failed"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.upload_path == reference.source_path
    assert File.exists?(stray)
  end

  test "keeps the source and the job successful when the source deletion is refused", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   deletion: refusing_deletion(:source)
                 )
      end)

    # the returned refusal stays bounded and the job stays successful
    assert log =~ "import_source_cleanup_failed"
    assert log =~ "reason=refused"
    assert log =~ audiobook.id
    refute log =~ storage_root

    ready = Library.get_audiobook!(audiobook.id)

    # the audiobook is ready and its master is published
    assert ready.state == :ready
    assert ready.master_path != nil

    # the refused deletion kept the source and its reference
    assert ready.upload_path == reference.source_path
    assert source_exists?(storage_root, reference)
  end

  test "logs a refused stage observation without raw values and still finishes", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    {audiobook, _reference} =
      accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    identity = %{job_id: 42, attempt: 1, attempted_at: DateTime.utc_now(:microsecond)}

    writer = fn record, stage, checkpoint_identity ->
      if stage == :checking_candidate do
        {:error, :refused}
      else
        write_checkpoint(record, stage, checkpoint_identity)
      end
    end

    log =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   import_identity: identity,
                   checkpoint_writer: writer
                 )
      end)

    assert log =~ "import_stage_observation_refused"
    assert log =~ "reason=refused"
    assert log =~ audiobook.id
    refute log =~ storage_root
    refute log =~ "job_id"
    refute log =~ DateTime.to_iso8601(identity.attempted_at)

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.import_stage["stage"] == "checking_published"
  end

  test "verifies and reuses a master that another attempt published first", %{
    tmp_dir: tmp_dir,
    storage_root: storage_root
  } do
    log = Path.join(tmp_dir, "invocations.log")
    {audiobook, reference} = accept_upload(tmp_dir, storage_root, MediaFixtures.mono_mp3(tmp_dir))

    assert {:ok, master_reference} = Storage.expected_master_path(reference, @title)
    master_path = Path.join(storage_root, master_reference)

    # The master appears while the candidate is verified, so the worker's own
    # publication finds a master that another attempt published first.
    capture = publishing_executable(tmp_dir, log, master_path)

    output =
      capture_log(fn ->
        assert :ok =
                 ImportWorker.import_audiobook(audiobook.id,
                   root: storage_root,
                   media_opts: [executable: capture]
                 )
      end)

    # the master of the other attempt was verified against the source and
    # reused, not overwritten
    refute output =~ "import_candidate_cleanup_failed"
    assert measurement_count(log) == 2

    ready = Library.get_audiobook!(audiobook.id)
    assert ready.state == :ready
    assert ready.master_path == master_reference
    assert ready.upload_path == nil
    refute source_exists?(storage_root, reference)
  end

  defp write_checkpoint(record, stage, identity) do
    with {:ok, _record} <-
           Library.record_import_stage(record, %{}, private_arguments: Map.put(identity, :stage, stage)) do
      :ok
    end
  end

  defp accept_upload(tmp_dir, storage_root, fixture) do
    extension = fixture |> Path.extname() |> String.trim_leading(".")

    upload = Path.join(tmp_dir, "upload.#{extension}")
    File.cp!(fixture, upload)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: upload, filename: "book.#{extension}"},
               %{author: @author, title: @title},
               root: storage_root
             )

    File.rm!(upload)

    metadata = %{title: @title, author: @author}

    assert {:ok, audiobook} =
             Library.accept_upload(metadata,
               private_arguments: %{staged_source: reference, storage_root: storage_root}
             )

    {audiobook, reference}
  end

  # The staged source is still on disk.
  defp source_exists?(storage_root, reference) do
    path = Path.join(storage_root, reference.source_path)

    File.exists?(path)
  end

  # The number of source measurement passes. A reused master is verified
  # against the source, so it measures the source a second time.
  defp measurement_count(log) do
    log
    |> invocations()
    |> Enum.count(fn args ->
      "-progress" in args and
        "-xerror" not in args and
        "-c:a" not in args and
        Enum.all?(args, &(not String.contains?(&1, "measured_I=")))
    end)
  end

  # The recorded invocations, in order.
  defp invocations(log) do
    log
    |> File.read!()
    |> String.split("---\n")
    |> Enum.map(&String.split(&1, "\n", trim: true))
    |> Enum.reject(&(&1 == []))
  end

  # A trusted fault injection for an expected, returned refusal: the
  # deletion answers with an error tuple, which the worker reports and
  # tolerates.
  defp refusing_deletion(kind) do
    fn
      ^kind, _operation -> {:error, :refused}
      _other, operation -> operation.()
    end
  end

  # A test-owned wrapper that records every argument array FFmpeg receives
  # and publishes the candidate as the book's master while the candidate is
  # verified, so the worker's own publication finds a master that another
  # attempt published first.
  defp publishing_executable(root, log, master_path) do
    path = Path.join(root, "publishing-#{Path.basename(log)}")
    real = System.find_executable("ffmpeg")

    script = [
      "#!/bin/sh",
      "log='#{log}'",
      ~s|for arg in "$@"; do printf '%s\n' "$arg" >> "$log"; done|,
      ~s|printf -- '---\n' >> "$log"|,
      "stage=other",
      "input=''",
      "previous=''",
      ~s|for arg in "$@"; do|,
      ~s|  case "$arg" in -xerror) stage=verification ;; esac|,
      ~s|  if [ "$previous" = "-i" ]; then input="$arg"; fi|,
      ~s|  previous="$arg"|,
      ~s|done|,
      ~s|if [ "$stage" = "verification" ] && [ "$input" != '#{master_path}' ]; then cp "$input" '#{master_path}' 2>/dev/null && chmod 600 '#{master_path}' 2>/dev/null; fi|,
      ~s|exec '#{real}' "$@"|
    ]

    File.write!(path, Enum.join(script, "\n"))
    File.chmod!(path, 0o700)
    path
  end
end
