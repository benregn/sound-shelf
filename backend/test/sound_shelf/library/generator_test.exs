defmodule SoundShelf.Library.GeneratorTest do
  @moduledoc """
  The audiobook generator builds valid books through the real action, so the
  fixtures behave like the ones the application creates.
  """

  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library

  test "honors the overrides" do
    audiobook =
      generate(
        audiobook(
          title: "Another Title",
          author: "Another Writer",
          storage_directory: "A. Writer/Another Book",
          upload_path: "A. Writer/Another Book/source.m4a"
        )
      )

    assert audiobook.title == "Another Title"
    assert audiobook.author == "Another Writer"
    assert audiobook.storage_directory == "A. Writer/Another Book"
    assert audiobook.upload_path == "A. Writer/Another Book/source.m4a"
    assert audiobook.state == :processing
  end

  test "reserves a distinct directory for every generated book" do
    first = generate(audiobook())
    second = generate(audiobook())

    assert first.storage_directory != second.storage_directory
    assert first.upload_path != second.upload_path

    ids = Library.list_audiobooks!().results |> Enum.map(& &1.id)
    assert first.id in ids
    assert second.id in ids
  end
end
