defmodule SoundShelf.Generator do
  @moduledoc """
  Test fixtures for the library.

  The audiobook generator calls the real `accept_upload` action, so a generated
  book is a valid audiobook with the same metadata, paths and uniqueness a
  client upload would get.

  The staged reference of a generated book is synthetic: it names a reserved
  identity and a reserved directory, but no files exist for it. The read-only
  library fixtures therefore need no media tools.

  The HLS generator calls the real `accept_hls` action in the same way. Its
  reservation is synthetic as well: it names a reserved identity and a
  reserved directory, but no directory exists on disk.
  """

  use Ash.Generator

  alias SoundShelf.Library.Audiobook

  @doc """
  Generates a valid audiobook.

  Every book reserves its own storage directory, so one test can create as many
  books as it needs. Any accepted field can be replaced through `overrides`.
  The staged reference can be replaced through the `:staged_source` override.
  """
  def audiobook(overrides \\ []) do
    {staged_source, overrides} = pop_staged_source(overrides)

    changeset_generator(
      Audiobook,
      :accept_upload,
      uses: [index: sequence(:audiobook_index, & &1)],
      defaults: fn _uses ->
        [
          title: "The Long Book",
          author: "A. Writer",
          series: "A Series",
          source_url: "https://example.com/books/the-long-book",
          cover_image_url: nil
        ]
      end,
      private_arguments: fn %{index: index} ->
        [staged_source: staged_source || staged_reference(index)]
      end,
      overrides: overrides
    )
  end

  defp pop_staged_source(overrides) when is_list(overrides),
    do: Keyword.pop(overrides, :staged_source, nil)

  defp pop_staged_source(overrides) when is_map(overrides),
    do: Map.pop(overrides, :staged_source, nil)

  @doc """
  Generates a valid HLS audiobook.

  Every book reserves its own storage directory, so one test can create as many
  HLS books as it needs. Any accepted field can be replaced through
  `overrides`. The reservation can be replaced through the `:reservation`
  override.
  """
  def hls_audiobook(overrides \\ []) do
    {reservation, overrides} = pop_reservation(overrides)

    changeset_generator(
      Audiobook,
      :accept_hls,
      uses: [index: sequence(:hls_audiobook_index, & &1)],
      defaults: fn _uses ->
        [
          title: "The Long Book",
          author: "A. Writer",
          series: "A Series",
          source_url: "https://example.com/books/the-long-book",
          cover_image_url: nil,
          playlist_url: "https://media.example.com/book/playlist.m3u8"
        ]
      end,
      private_arguments: fn %{index: index} ->
        [reservation: reservation || reserved_identity(index)]
      end,
      overrides: overrides
    )
  end

  defp pop_reservation(overrides) when is_list(overrides),
    do: Keyword.pop(overrides, :reservation, nil)

  defp pop_reservation(overrides) when is_map(overrides),
    do: Map.pop(overrides, :reservation, nil)

  # The reservation has the shape of a reserved identity, but names no
  # directory on disk.
  defp reserved_identity(index) do
    directory = "A. Writer/The HLS Book #{index}"

    %{audiobook_id: Ash.UUIDv7.generate(), storage_directory: directory}
  end

  # The reference has the shape of a staged source, but names no real file.
  defp staged_reference(index) do
    directory = "A. Writer/The Long Book #{index}"

    %SoundShelf.Storage.Source{
      audiobook_id: Ash.UUIDv7.generate(),
      storage_directory: directory,
      source_path: "#{directory}/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }
  end
end
