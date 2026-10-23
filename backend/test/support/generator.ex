defmodule SoundShelf.Generator do
  @moduledoc """
  Test fixtures for the library.

  The audiobook generator calls the real `accept_upload` action, so a generated
  book is a valid audiobook with the same metadata, paths and uniqueness a
  client upload would get.
  """

  use Ash.Generator

  alias SoundShelf.Library.Audiobook

  @doc """
  Generates a valid audiobook.

  Every book reserves its own storage directory, so one test can create as many
  books as it needs. Any accepted field can be replaced through `overrides`.
  """
  def audiobook(overrides \\ []) do
    changeset_generator(
      Audiobook,
      :accept_upload,
      uses: [index: sequence(:audiobook_index, & &1)],
      defaults: fn %{index: index} ->
        [
          title: "The Long Book",
          author: "A. Writer",
          series: "A Series",
          source_url: "https://example.com/books/the-long-book",
          storage_directory: "A. Writer/The Long Book #{index}",
          upload_path: "A. Writer/The Long Book #{index}/source.m4a"
        ]
      end,
      overrides: overrides
    )
  end
end
