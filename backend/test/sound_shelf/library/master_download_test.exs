defmodule SoundShelf.Library.MasterDownloadTest do
  @moduledoc """
  The trusted resolution of an audiobook's owned ready master.

  The action takes the audiobook ID and nothing else. It reloads the record,
  distinguishes an unknown audiobook, an audiobook that is not ready and a
  ready audiobook whose owned master cannot be served, and it resolves the
  master through the storage module's checked owned-master resolution.

  The result is technical file information for trusted server code. It is
  never a public response.
  """

  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.ImportWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"

  test "a ready audiobook resolves the same MP3 master that was published", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :available
    assert download.path == Path.join(storage_root, master_path)
    assert download.filename == "The Long Book.mp3"
    assert download.media_type == "audio/mpeg"

    # The resolved file is the published master itself, not a copy of it.
    published = Path.join(storage_root, master_path)

    assert File.read!(download.path) == File.read!(published)
  end

  test "a ready audiobook resolves the same M4A master that was published", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "m4a", "aac")

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :available
    assert download.path == Path.join(storage_root, master_path)
    assert download.filename == "The Long Book.m4a"
    assert download.media_type == "audio/mp4"
  end

  test "a master published by the import worker resolves to that master", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    input_root = Path.join(root, "input")
    File.mkdir!(input_root)

    input = MediaFixtures.mono_mp3(input_root)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: @author, title: @title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    audiobook = generate(audiobook(staged_source: reference))

    assert :ok = ImportWorker.import_audiobook(audiobook.id, root: storage_root)

    ready = Library.get_audiobook!(audiobook.id)

    assert ready.state == :ready
    # The worker removed the source and cleared its reference. The master
    # stays downloadable.
    assert ready.upload_path == nil

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :available
    assert download.path == Path.join(storage_root, ready.master_path)
    assert download.filename == "The Long Book.mp3"
    assert download.media_type == "audio/mpeg"
  end

  test "a malformed audiobook ID is not found" do
    assert {:ok, download} = Library.master_download("not-a-uuid")

    assert download.outcome == :not_found
    assert download.path == nil
    assert download.filename == nil
    assert download.media_type == nil
  end

  test "an unknown audiobook ID is not found" do
    assert {:ok, download} = Library.master_download(Ash.UUIDv7.generate())

    assert download.outcome == :not_found
    assert download.path == nil
  end

  test "a processing audiobook is not ready" do
    audiobook = generate(audiobook())

    assert {:ok, download} = Library.master_download(audiobook.id)

    assert download.outcome == :not_ready
    assert download.path == nil
  end

  test "a failed audiobook is not ready" do
    audiobook = generate(audiobook())

    {:ok, failed} =
      Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "The import ran out of time."})

    assert {:ok, download} = Library.master_download(failed.id)

    assert download.outcome == :not_ready
    assert download.path == nil
  end

  test "a missing master file is unavailable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    master = Path.join(storage_root, master_path)
    File.rm!(master)

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :unavailable
    assert download.reason == :master_missing
    assert download.path == nil
  end

  test "an unreadable master file is unavailable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    master = Path.join(storage_root, master_path)
    File.chmod!(master, 0o000)

    assert {:ok, download} = download(ready, storage_root)

    if root_user?() do
      # A root user reads every file, so the unreadable case needs an ordinary user.
      assert download.outcome == :available
    else
      assert download.outcome == :unavailable
      assert download.reason == :master_unreadable
      assert download.path == nil
    end
  end

  test "an empty master file is unavailable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    master = Path.join(storage_root, master_path)
    File.write!(master, "")

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :unavailable
    assert download.reason == :invalid_master
    assert download.path == nil
    assert download.filename == nil
    assert download.media_type == nil
  end

  test "a master file that is not private is unavailable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    master = Path.join(storage_root, master_path)
    File.chmod!(master, 0o644)

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :unavailable
    assert download.reason == :master_unreadable
    assert download.path == nil
  end

  test "a symlinked master is refused", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame")

    master = Path.join(storage_root, master_path)
    other = Path.join(storage_root, Path.dirname(master_path) <> "/other.mp3")
    File.write!(other, "other bytes")
    File.chmod!(other, 0o600)
    File.rm!(master)
    File.ln_s!(other, master)

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :unavailable
    assert download.reason == :master_unreadable
    assert download.path == nil
  end

  test "a foreign owner marker is refused", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, storage_directory: storage_directory} =
      ready_audiobook(root, "mp3", "libmp3lame")

    marker = Path.join([storage_root, storage_directory, ".sound-shelf-owner"])

    File.write!(
      marker,
      Jason.encode!(%{
        version: 2,
        audiobook_id: Ash.UUIDv7.generate(),
        storage_directory: storage_directory
      })
    )

    File.chmod!(marker, 0o600)

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :unavailable
    assert download.reason == :not_owned
    assert download.path == nil
  end

  test "a deleted source and its leftover attempt do not make a ready audiobook unusable", %{
    tmp_dir: root
  } do
    %{
      ready: ready,
      storage_root: storage_root,
      master_path: master_path,
      source_path: source_path
    } =
      ready_audiobook(root, "mp3", "libmp3lame")

    # The source is gone and its attempt directory is left behind, as a
    # cleanup that did not finish would leave it.
    source = Path.join(storage_root, source_path)
    attempt = Path.join(storage_root, Path.dirname(source_path))

    File.rm!(source)
    File.rm_rf!(attempt)

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :available
    assert download.path == Path.join(storage_root, master_path)
  end

  test "a practical artwork warning does not make a ready audiobook unusable", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root, master_path: master_path} =
      ready_audiobook(root, "mp3", "libmp3lame", warning: "The artwork could not be embedded.")

    assert ready.cover_error == "The artwork could not be embedded."

    assert {:ok, download} = download(ready, storage_root)

    assert download.outcome == :available
    assert download.path == Path.join(storage_root, master_path)
  end

  test "the resolution writes nothing", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root, "mp3", "libmp3lame")

    before = Ash.get!(Audiobook, ready.id)
    jobs_before = jobs(ready.id)

    assert {:ok, _download} = download(ready, storage_root)

    after_resolution = Ash.get!(Audiobook, ready.id)

    assert after_resolution.state == before.state
    assert after_resolution.master_path == before.master_path
    assert after_resolution.upload_path == before.upload_path
    assert after_resolution.cover_error == before.cover_error
    assert after_resolution.updated_at == before.updated_at
    assert jobs(ready.id) == jobs_before
  end

  test "the action takes the audiobook ID and nothing else" do
    action = Ash.Resource.Info.action(Audiobook, :master_download)

    public = action.arguments |> Enum.filter(& &1.public?) |> Enum.map(& &1.name)
    private = action.arguments |> Enum.reject(& &1.public?) |> Enum.map(& &1.name)

    assert public == [:audiobook_id]
    assert private == [:storage_root]
  end

  test "a caller cannot choose a path, a filename or a root" do
    audiobook = generate(audiobook())

    for input <- [%{path: "/etc/passwd"}, %{filename: "other.mp3"}, %{root: "/tmp"}] do
      assert {:error, %Ash.Error.Invalid{}} = Library.master_download(audiobook.id, input)
    end
  end

  # The trusted resolution of a ready audiobook's owned master.
  defp download(ready, storage_root) do
    Library.master_download(ready.id, private_arguments: %{storage_root: storage_root})
  end

  # A practical artwork warning, recorded while the audiobook processes.
  defp warn(audiobook, nil), do: audiobook

  defp warn(audiobook, warning) do
    {:ok, warned} =
      Library.record_artwork_warning(audiobook, %{}, private_arguments: %{cover_error: warning})

    warned
  end

  # The number of import jobs the queue owns for an audiobook.
  defp jobs(audiobook_id) do
    Oban.Job
    |> where([job], job.args["audiobook_id"] == ^audiobook_id)
    |> Repo.aggregate(:count)
  end

  # Whether the tests run as the root user, which reads every file.
  defp root_user? do
    {uid, 0} = System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true)
    String.trim(uid) == "0"
  end

  # A ready audiobook whose owned master was published from a real file.
  #
  # The reservation, the candidate and the publication are the storage
  # module's own path, so the resolved master is the one that was published.
  defp ready_audiobook(root, extension, encoder, opts \\ []) do
    storage_root = Path.join(root, "storage-#{extension}")
    input_root = Path.join(root, "input-#{extension}")
    File.mkdir!(input_root)

    input = MediaFixtures.audio(input_root, extension, encoder)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.#{extension}"},
               %{author: @author, title: @title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, @title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference))

    audiobook = warn(audiobook, Keyword.get(opts, :warning))

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{
      ready: ready,
      storage_root: storage_root,
      storage_directory: reference.storage_directory,
      master_path: master_path,
      source_path: reference.source_path
    }
  end
end
