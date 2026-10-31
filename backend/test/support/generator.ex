defmodule SoundShelf.Generator do
  @moduledoc """
  Test fixtures for the library.

  The audiobook generator calls the real `accept_upload` action, so a generated
  book is a valid audiobook with the same metadata, paths and uniqueness a
  client upload would get.

  The staged reference of a generated book is synthetic: it names a reserved
  identity and a reserved directory, but no files exist for it. The read-only
  library fixtures therefore need no media tools.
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

  # The reference has the shape of a staged source, but names no real file.
  defp staged_reference(index) do
    directory = "A. Writer/The Long Book #{index}"

    %{
      audiobook_id: Ash.UUIDv7.generate(),
      storage_directory: directory,
      source_path: "#{directory}/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }
  end
end
