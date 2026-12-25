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
  @scopes ["user:content:manage", "user:content:view", "offline_access"]
  @cover_bytes <<255, 216, 255, 224, 0, 16, "JFIF", 0, 1, 1, 0, 0, 1, 0, 1, 0, 0, 255, 217>>

  def ready_audiobook(root, title \\ nil) do
    ready_audiobook_in_storage(
      Path.join(root, "storage"),
      Path.join(root, "input"),
      title
    )
  end

  # The `:cover` option is cover-enrichment fixture setup only: `:saved`
  # stores and records the cover bytes, `:unreadable` removes the saved file
  # after recording it (keeping the database reference), and `:missing`
  # records nothing. Every cover variant carries a distinct original
  # `cover_image_url` canary; the delivery flow must never read or fetch it.
  def ready_audiobook_in_storage(storage_root, input_root, title \\ nil, opts \\ []) do
    title = title || "The Long Book #{System.unique_integer([:positive])}"
    cover = Keyword.get(opts, :cover)
    File.mkdir_p!(input_root)

    extension = Keyword.get(opts, :extension, "mp3")
    codec = Keyword.get(opts, :codec, "libmp3lame")
    input = MediaFixtures.audio(input_root, extension, codec)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.#{extension}"},
               %{author: @author, title: title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    audiobook =
      generate(
        audiobook(
          staged_source: reference,
          title: title,
          cover_image_url: cover_canary(cover)
        )
      )

    {audiobook, cover_extras} = maybe_record_cover(cover, reference, audiobook, storage_root)

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    Map.merge(
      %{ready: ready, storage_root: storage_root, master_path: master_path, reference: reference},
      cover_extras
    )
  end

  defp cover_canary(nil), do: nil

  defp cover_canary(cover) when cover in [:saved, :unreadable, :missing] do
    "https://covers.example.test/canary-#{System.unique_integer([:positive])}.jpg"
  end

  # The cover is stored through the storage module's own path and recorded
  # while the generated audiobook is still processing, exactly like the
  # import worker records it. An unreadable cover keeps the database
  # reference but loses its file, so the trusted read resolves unavailable
  # without depending on permission bits or the test user.
  defp maybe_record_cover(cover, reference, audiobook, storage_root)
       when cover in [:saved, :unreadable] do
    assert {:ok, stored} =
             Storage.store_cover(reference, @cover_bytes, "image/jpeg", root: storage_root)

    assert {:ok, covered} =
             Library.record_cover_result(audiobook, %{},
               private_arguments: %{cover_path: stored.cover_path, cover_error: nil}
             )

    if cover == :unreadable do
      storage_root |> Path.join(stored.cover_path) |> File.rm!()
    end

    {covered, %{cover_bytes: @cover_bytes, cover_path: stored.cover_path}}
  end

  defp maybe_record_cover(_no_cover, _reference, audiobook, _storage_root), do: {audiobook, %{}}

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
