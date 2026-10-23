defmodule SoundShelf.Library.AudiobookTest do
  use SoundShelf.DataCase, async: true

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook

  @master_path "A. Writer/The Long Book/The Long Book.m4a"

  describe "accept_upload/1" do
    test "stores an approved upload as a processing audiobook" do
      assert {:ok, audiobook} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 series: "A Series",
                 source_url: "https://example.com/books/the-long-book",
                 upload_path: "A. Writer/The Long Book/source.m4a",
                 storage_directory: "A. Writer/The Long Book"
               })

      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.series == "A Series"
      assert audiobook.source_url == "https://example.com/books/the-long-book"
      assert audiobook.acquisition_kind == :upload
      assert audiobook.state == :processing
      assert audiobook.activity == nil
      assert audiobook.master_path == nil
      assert audiobook.upload_path == "A. Writer/The Long Book/source.m4a"
      assert audiobook.storage_directory == "A. Writer/The Long Book"
      assert %DateTime{} = audiobook.inserted_at
      assert %DateTime{} = audiobook.updated_at
    end

    test "leaves optional metadata empty" do
      assert {:ok, audiobook} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 upload_path: "A. Writer/The Long Book/source.m4a",
                 storage_directory: "A. Writer/The Long Book"
               })

      assert audiobook.series == nil
      assert audiobook.source_url == nil
    end

    test "requires a title, an author, a source and a storage directory" do
      assert {:error, error} =
               Library.accept_upload(%{
                 upload_path: "A. Writer/The Long Book/source.m4a",
                 storage_directory: "A. Writer/The Long Book"
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:title, :author]
    end

    test "requires the upload to name a source" do
      assert {:error, error} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 storage_directory: "A. Writer/The Long Book"
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:upload_path]
    end

    test "rejects paths that leave the storage root" do
      for path <- [
            "/A. Writer/The Long Book",
            "A. Writer/../../etc/passwd",
            "A. Writer/..",
            "..",
            "A. Writer\\The Long Book"
          ] do
        assert {:error, error} =
                 Library.accept_upload(%{
                   title: "The Long Book",
                   author: "A. Writer",
                   upload_path: path,
                   storage_directory: "A. Writer/The Long Book"
                 })

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:upload_path]
      end
    end

    test "rejects a storage directory that leaves the storage root" do
      assert {:error, error} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 upload_path: "A. Writer/The Long Book/source.m4a",
                 storage_directory: "/A. Writer/The Long Book"
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:storage_directory]
    end

    test "rejects paths that are not canonical" do
      for path <- [
            "A. Writer/./The Long Book",
            "A. Writer//The Long Book",
            "./A. Writer/The Long Book",
            "A. Writer/The Long Book/."
          ] do
        assert {:error, error} =
                 Library.accept_upload(%{
                   title: "The Long Book",
                   author: "A. Writer",
                   upload_path: "A. Writer/The Long Book/source.m4a",
                   storage_directory: path
                 })

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:storage_directory]
      end
    end

    test "rejects a source reference that is not canonical" do
      for path <- [
            "A. Writer/./source.m4a",
            "A. Writer//source.m4a",
            "./A. Writer/source.m4a"
          ] do
        assert {:error, error} =
                 Library.accept_upload(%{
                   title: "The Long Book",
                   author: "A. Writer",
                   upload_path: path,
                   storage_directory: "A. Writer/The Long Book"
                 })

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:upload_path]
      end
    end

    test "does not accept state, approved metadata or a master reference" do
      assert {:error, error} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 upload_path: "A. Writer/The Long Book/source.m4a",
                 storage_directory: "A. Writer/The Long Book",
                 state: :ready,
                 master_path: @master_path,
                 acquisition_kind: :hls
               })

      assert %Ash.Error.Invalid{} = error
      assert Enum.sort(invalid_inputs(error)) == [:acquisition_kind, :master_path, :state]
    end
  end

  describe "lifecycle" do
    test "mark_ready publishes a master and clears the source reference" do
      audiobook = create_audiobook()

      assert {:ok, preparing} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert {:ok, ready} =
               Library.mark_ready(preparing, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
      assert ready.master_path == @master_path
      assert ready.upload_path == nil
      assert ready.activity == nil

      reloaded = reload(ready)
      assert reloaded.state == :ready
      assert reloaded.activity == nil
    end

    test "mark_ready refuses a master reference that is not canonical" do
      audiobook = create_audiobook()

      assert {:error, error} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: "A. Writer/./x.m4a"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:master_path]
      assert reload(audiobook).state == :processing
    end

    test "mark_ready is refused without the trusted internal path" do
      audiobook = create_audiobook()

      assert {:error, error} = Library.mark_ready(audiobook, %{master_path: @master_path})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.mark_ready(audiobook, %{})
      assert %Ash.Error.Invalid{} = error

      assert reload(audiobook).state == :processing
    end

    test "mark_ready refuses a master reference that leaves the storage root" do
      audiobook = create_audiobook()

      assert {:error, error} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: "/tmp/T.m4a"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :processing
      assert reload(audiobook).master_path == nil
    end

    test "mark_ready does not look at the filesystem" do
      audiobook = create_audiobook()

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
    end

    test "mark_failed records the error and keeps the source reference" do
      audiobook = create_audiobook()

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      assert failed.state == :failed
      assert failed.last_error == "ffmpeg failed"
      assert failed.upload_path == "A. Writer/The Long Book/source.m4a"
    end

    test "retry starts a new attempt without touching approved metadata" do
      audiobook = create_audiobook()

      {:ok, failed} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:ok, processing} = Library.retry(failed)

      assert processing.state == :processing
      assert processing.last_error == nil
      assert processing.upload_path == "A. Writer/The Long Book/source.m4a"
      assert processing.title == audiobook.title
      assert processing.author == audiobook.author
      assert processing.series == audiobook.series
      assert processing.source_url == audiobook.source_url
      assert processing.storage_directory == audiobook.storage_directory
      assert processing.acquisition_kind == :upload
    end

    test "no lifecycle action accepts metadata or a master reference" do
      audiobook = create_audiobook()

      for action <- [:record_activity, :mark_failed, :retry] do
        assert {:error, error} = apply(Library, action, [audiobook, %{title: "Another title"}])
        assert %Ash.Error.Invalid{} = error
      end

      assert {:error, error} = Library.mark_ready(audiobook, %{master_path: @master_path})
      assert %Ash.Error.Invalid{} = error
    end

    test "does not accept the private arguments as ordinary input" do
      audiobook = create_audiobook()

      assert {:error, error} = Library.record_activity(audiobook, %{activity: :preparing})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.mark_failed(audiobook, %{last_error: "boom"})
      assert %Ash.Error.Invalid{} = error

      assert reload(audiobook).activity == nil
      assert reload(audiobook).last_error == nil
    end

    test "record_activity stores the current activity" do
      audiobook = create_audiobook()

      assert {:ok, book} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert book.activity == :preparing
      assert book.state == :processing
    end

    test "record_activity is refused when the audiobook already finished" do
      audiobook = create_audiobook()
      stale = audiobook

      {:ok, _} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_activity(stale, %{}, private_arguments: %{activity: :verifying})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).activity == nil
    end

    test "record_activity is refused when the audiobook already failed" do
      audiobook = create_audiobook()
      stale = audiobook

      {:ok, _} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:error, error} =
               Library.record_activity(stale, %{}, private_arguments: %{activity: :verifying})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).activity == nil
    end

    test "record_activity only accepts known activities" do
      audiobook = create_audiobook()

      assert {:error, error} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :sleeping})

      assert %Ash.Error.Invalid{} = error
    end
  end

  describe "stale records" do
    test "mark_ready refuses a record whose persisted state already changed" do
      audiobook = create_audiobook()
      stale = audiobook
      {:ok, _} = Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert stale.state == :processing
      assert reload(stale).state == :failed

      assert {:error, error} =
               Library.mark_ready(stale, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :failed
      assert reload(audiobook).master_path == nil
    end

    test "mark_failed refuses a record whose persisted state already changed" do
      audiobook = create_audiobook()
      stale = audiobook

      {:ok, _} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_failed(stale, %{}, private_arguments: %{last_error: "boom"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :ready
      assert reload(audiobook).last_error == nil
    end

    test "retry refuses a record whose persisted state already changed" do
      audiobook = create_audiobook()
      stale = audiobook

      {:ok, failed} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      {:ok, _} = Library.retry(failed)

      assert {:error, error} = Library.retry(stale)
      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :processing
    end

    test "a completed audiobook cannot be completed twice" do
      audiobook = create_audiobook()
      stale = audiobook

      {:ok, _} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_ready(stale, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :ready
    end
  end

  describe "collisions" do
    test "two audiobooks cannot reserve the same storage directory" do
      create_audiobook()

      assert {:error, error} =
               Library.accept_upload(%{
                 title: "Another Book",
                 author: "A. Writer",
                 upload_path: "A. Writer/Another Book/source.m4a",
                 storage_directory: "A. Writer/The Long Book"
               })

      assert %Ash.Error.Invalid{} = error
    end

    test "two audiobooks cannot publish the same master" do
      first = create_audiobook()
      second = create_audiobook(%{storage_directory: "A. Writer/Another Book"})
      {:ok, _} = Library.mark_ready(first, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_ready(second, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(second).state == :processing
    end
  end

  describe "reads" do
    test "lists and reads audiobooks" do
      audiobook = create_audiobook()

      assert [listed] = Library.list_audiobooks!()
      assert listed.id == audiobook.id

      assert fetched = Library.get_audiobook!(audiobook.id)
      assert fetched.id == audiobook.id
    end

    test "does not offer a generic update" do
      actions = Ash.Resource.Info.actions(Audiobook)

      assert Enum.map(actions, & &1.name) == [
               :accept_upload,
               :read,
               :list,
               :record_activity,
               :mark_ready,
               :mark_failed,
               :retry
             ]

      assert Enum.all?(actions, &(&1.type in [:create, :read, :update]))
      refute Enum.any?(actions, &(&1.type in [:destroy, :action]))
    end
  end

  describe "known values" do
    test "the resource declares the known states, acquisition kinds and activities" do
      assert known_values(:state) == [:failed, :processing, :ready]
      assert known_values(:acquisition_kind) == [:upload]
      assert known_values(:activity) == [:acquiring, :preparing, :verifying]
    end
  end

  defp create_audiobook(overrides \\ %{}) do
    attrs =
      Map.merge(
        %{
          title: "The Long Book",
          author: "A. Writer",
          series: "A Series",
          source_url: "https://example.com/books/the-long-book",
          upload_path: "A. Writer/The Long Book/source.m4a",
          storage_directory: "A. Writer/The Long Book"
        },
        overrides
      )

    {:ok, audiobook} = Library.accept_upload(attrs)
    audiobook
  end

  defp reload(audiobook), do: Library.get_audiobook!(audiobook.id)

  defp known_values(attribute) do
    Audiobook
    |> Ash.Resource.Info.attribute(attribute)
    |> Map.fetch!(:constraints)
    |> Keyword.fetch!(:one_of)
    |> Enum.sort()
  end

  defp invalid_inputs(%Ash.Error.Invalid{errors: errors}) do
    Enum.map(errors, fn
      %Ash.Error.Changes.Required{field: field} -> field
      %Ash.Error.Changes.InvalidAttribute{field: field} -> field
      %Ash.Error.Changes.InvalidArgument{field: field} -> field
      %Ash.Error.Invalid.NoSuchInput{input: input} -> input
      other -> other
    end)
  end
end
