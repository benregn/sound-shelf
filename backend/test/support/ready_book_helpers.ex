defmodule SoundShelf.ReadyBookHelpers do
  @moduledoc """
  Creates ready audiobooks with real published masters for tests.

  The reservation, the candidate and the publication are the storage
  module's own path, and the audiobook runs through the real acceptance and
  lifecycle actions, so the published master is the owned master the domain
  resolves.
  """

  import ExUnit.Assertions
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Storage

  @doc """
  Publishes a real audio file as the owned master of a new ready audiobook.

  The input is a real media file outside the storage root. Returns the ready
  record, the storage root, the relative master path and its absolute path.
  """
  def ready_audiobook(storage_root, input, opts \\ []) do
    # The storage directory and the master path are owned per book and are
    # unique across the library, so the default title is unique per call.
    title = Keyword.get(opts, :title, "The Long Book #{System.unique_integer([:positive])}")
    author = Keyword.get(opts, :author, "A. Writer")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: Path.basename(input)},
               %{author: author, title: title},
               root: storage_root,
               max_upload_bytes: Keyword.get(opts, :max_upload_bytes, 1_000_000)
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference))

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{
      ready: ready,
      storage_root: storage_root,
      storage_directory: reference.storage_directory,
      master_path: master_path,
      absolute_master_path: Path.join(storage_root, master_path)
    }
  end
end
