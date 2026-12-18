defmodule SoundShelf.Yoto.DeliveryFixture do
  @moduledoc """
  Shared fixtures for Yoto delivery tests.

  The ready audiobook is built through the real owned storage and ready-state
  actions with a short synthetic MP3 fixture. Its initial import job is only
  fixture history; delivery tests compare counts instead of executing it.
  """

  import ExUnit.Assertions
  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage
  alias SoundShelf.Yoto

  @author "A. Writer"
  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "offline_access"]

  def ready_audiobook(root, title \\ nil) do
    ready_audiobook_in_storage(
      Path.join(root, "storage"),
      Path.join(root, "input"),
      title
    )
  end

  def ready_audiobook_in_storage(storage_root, input_root, title \\ nil) do
    title = title || "The Long Book #{System.unique_integer([:positive])}"
    File.mkdir_p!(input_root)

    input = MediaFixtures.audio(input_root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: @author, title: title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference, title: title))

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{ready: ready, storage_root: storage_root, master_path: master_path, reference: reference}
  end

  def configured_storage_root do
    :sound_shelf
    |> Application.get_env(SoundShelf.Storage)
    |> Keyword.fetch!(:root)
  end

  def connect do
    assert {:ok, connection} =
             Yoto.save_connection(%{
               tokens: @pair,
               expires_at: ~U[2030-01-01 00:00:00Z],
               scopes: @scopes
             })

    connection
  end

  def connect_expired do
    assert {:ok, connection} =
             Yoto.save_connection(%{
               tokens: @pair,
               expires_at: ~U[2020-01-01 00:00:00Z],
               scopes: @scopes
             })

    connection
  end
end
