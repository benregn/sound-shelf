defmodule SoundShelf.Library.GeneratorTest do
  @moduledoc """
  The audiobook generator builds valid books through the real action, so the
  fixtures behave like the ones the application creates.
  """

  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library

  test "honors the overrides" do
    directory = "A. Writer/Another Book"
    source_path = "#{directory}/.source-#{Ash.UUIDv7.generate()}/source.m4a"

    audiobook =
      generate(
        audiobook(
          title: "Another Title",
          author: "Another Writer",
          staged_source: %SoundShelf.Storage.Source{
            audiobook_id: Ash.UUIDv7.generate(),
            storage_directory: directory,
            source_path: source_path
          }
        )
      )

    assert audiobook.title == "Another Title"
    assert audiobook.author == "Another Writer"
    assert audiobook.storage_directory == directory
    assert audiobook.upload_path == source_path
    assert audiobook.state == :processing
  end

  test "reserves a distinct directory for every generated book" do
    first = generate(audiobook())
    second = generate(audiobook())

    assert first.storage_directory != second.storage_directory
    assert first.upload_path != second.upload_path
    assert first.id != second.id

    ids = Library.list_audiobooks!().results |> Enum.map(& &1.id)
    assert first.id in ids
    assert second.id in ids
  end

  test "leaves the import job of a generated book unexecuted" do
    book = generate(audiobook())

    # the generator calls the real action, so the book owns an import job.
    # The queue runs manually in tests, so the job stays unexecuted.
    assert [job] = Repo.all(Oban.Job)

    assert job.args == %{"audiobook_id" => book.id}
    assert job.worker == "SoundShelf.Library.ImportWorker"
    assert job.queue == "imports"
    assert job.state == "available"
    assert job.attempt == 0
    assert job.attempted_at == nil
    assert job.completed_at == nil
  end
end
