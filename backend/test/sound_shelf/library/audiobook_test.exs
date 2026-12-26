defmodule SoundShelf.Library.AudiobookTest do
  use SoundShelf.DataCase, async: true

  import SoundShelf.Generator

  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.Library.Audiobook.Changes.RecordHlsSource
  alias SoundShelf.Storage.Source
  alias SoundShelfWeb.Endpoint

  @master_path "A. Writer/The Long Book/The Long Book.m4a"

  describe "accept_upload/1" do
    test "stores an approved upload as a processing audiobook" do
      reference = staged_reference()

      assert {:ok, audiobook} =
               Library.accept_upload(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   series: "A Series",
                   source_url: "https://example.com/books/the-long-book"
                 },
                 private_arguments: %{staged_source: reference}
               )

      assert audiobook.title == "The Long Book"
      assert audiobook.author == "A. Writer"
      assert audiobook.series == "A Series"
      assert audiobook.source_url == "https://example.com/books/the-long-book"
      assert audiobook.cover_image_url == nil
      assert audiobook.cover_path == nil
      assert audiobook.acquisition_kind == :upload
      assert audiobook.state == :processing
      assert audiobook.activity == nil
      assert audiobook.master_path == nil
      assert audiobook.id == reference.audiobook_id
      assert audiobook.storage_directory == reference.storage_directory
      assert audiobook.upload_path == reference.source_path
      assert %DateTime{} = audiobook.inserted_at
      assert %DateTime{} = audiobook.updated_at
    end

    test "accepts an optional bounded HTTPS cover URL without fetching it" do
      cover_url = "https://covers.example.com/book.jpg"

      assert {:ok, audiobook} =
               Library.accept_upload(
                 %{title: "The Long Book", author: "A. Writer", cover_image_url: cover_url},
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert audiobook.cover_image_url == cover_url
      assert audiobook.cover_path == nil
    end

    test "accepts hostname, IPv4 and IPv6 cover URLs on the default port" do
      for cover_url <- [
            "https://covers.example.com/book.jpg",
            "https://covers.example.com:443/book.jpg",
            "https://203.0.113.10/book.jpg",
            "https://[2001:db8::1]/book.jpg"
          ] do
        assert {:ok, audiobook} =
                 Library.accept_upload(
                   %{title: "The Long Book", author: "A. Writer", cover_image_url: cover_url},
                   private_arguments: %{staged_source: staged_reference()}
                 )

        assert audiobook.cover_image_url == cover_url
      end
    end

    test "rejects unsafe or oversized cover URL syntax" do
      for cover_url <- [
            "http://covers.example.com/book.jpg",
            "https://user:password@covers.example.com/book.jpg",
            "https:///book.jpg",
            "https://covers.example.com:8443/book.jpg",
            "https://covers.example.com:bad/book.jpg",
            "https://[unclosed",
            "not a URL",
            <<255>>,
            String.duplicate("x", 2049)
          ] do
        assert {:error, error} =
                 Library.accept_upload(
                   %{title: "The Long Book", author: "A. Writer", cover_image_url: cover_url},
                   private_arguments: %{staged_source: staged_reference()}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:cover_image_url]
      end
    end

    test "leaves optional metadata empty" do
      assert {:ok, audiobook} =
               Library.accept_upload(
                 %{title: "The Long Book", author: "A. Writer"},
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert audiobook.series == nil
      assert audiobook.source_url == nil
      assert audiobook.cover_image_url == nil
      assert audiobook.cover_path == nil
    end

    test "requires a title and an author" do
      assert {:error, error} =
               Library.accept_upload(
                 %{},
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:title, :author]
    end

    test "keeps the authoritative metadata validation" do
      assert {:error, error} =
               Library.accept_upload(
                 %{title: String.duplicate("x", 513), author: "A. Writer"},
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:title]
    end

    test "requires the staged source" do
      assert {:error, error} =
               Library.accept_upload(%{title: "The Long Book", author: "A. Writer"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:staged_source]

      # the missing argument is the only rejection: nothing is committed,
      # nothing is enqueued and no reservation is left behind
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "does not accept ordinary cover paths or cover errors" do
      assert {:error, error} =
               Library.accept_upload(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   cover_path: "A. Writer/The Long Book/cover.jpg",
                   cover_error: "client-controlled warning"
                 },
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert %Ash.Error.Invalid{} = error
      assert error |> invalid_inputs() |> Enum.sort() == [:cover_error, :cover_path]
    end

    test "does not accept an ordinary identity, path, state, activity, master, error or kind" do
      assert {:error, error} =
               Library.accept_upload(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   id: Ash.UUIDv7.generate(),
                   upload_path: "A. Writer/The Long Book/source.m4a",
                   storage_directory: "A. Writer/The Long Book",
                   state: :ready,
                   activity: :preparing,
                   master_path: @master_path,
                   last_error: "boom",
                   cover_error: "boom",
                   acquisition_kind: :hls
                 },
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert %Ash.Error.Invalid{} = error

      assert error |> invalid_inputs() |> Enum.sort() ==
               [
                 :acquisition_kind,
                 :activity,
                 :cover_error,
                 :id,
                 :last_error,
                 :master_path,
                 :state,
                 :storage_directory,
                 :upload_path
               ]
    end

    test "does not accept the staged source as ordinary input" do
      assert {:error, error} =
               Library.accept_upload(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 staged_source: staged_reference()
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:staged_source]
    end

    test "rejects a staged source that is not the typed reference" do
      for reference <- [
            # a plain map of the same fields is not the reference
            Map.from_struct(staged_reference()),
            # an extra value on a plain map
            staged_reference() |> Map.from_struct() |> Map.put(:extra, "boom"),
            # a missing value
            Map.delete(staged_reference(), :source_path),
            # a struct tag on a map with extra keys
            staged_reference()
            |> Map.from_struct()
            |> Map.merge(%{__struct__: Source, extra: "boom"}),
            # a value that is not a string
            %Source{staged_reference() | storage_directory: 42},
            # no staged source
            %Source{staged_reference() | source_path: nil},
            # an identity that is not a reserved one
            %Source{staged_reference() | audiobook_id: "not-an-identity"},
            # a source outside the reserved directory
            %Source{staged_reference() | source_path: "A. Writer/Another Book/source.mp3"},
            # not a map at all
            "A. Writer/The Long Book/source.mp3"
          ] do
        assert {:error, error} =
                 Library.accept_upload(
                   %{title: "The Long Book", author: "A. Writer"},
                   private_arguments: %{staged_source: reference}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:staged_source]
      end
    end

    test "rejects a source path that is not canonical" do
      reference = staged_reference()

      assert {:error, error} =
               Library.accept_upload(
                 %{title: "The Long Book", author: "A. Writer"},
                 private_arguments: %{
                   staged_source: %{
                     reference
                     | source_path: reference.storage_directory <> "/./source.mp3"
                   }
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:upload_path]
    end

    test "rejects a staged source whose identity is a valid non-v7 UUID" do
      reference = %Source{staged_reference() | audiobook_id: Ecto.UUID.generate()}

      assert {:error, error} =
               Library.accept_upload(
                 %{title: "The Long Book", author: "A. Writer"},
                 private_arguments: %{staged_source: reference}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:staged_source]
    end

    test "rejects a staged source whose directory is not a reserved author and book" do
      for directory <- [
            # a book without its author
            "The Long Book",
            # more than an author and a book
            "A. Writer/The Long Book/extra",
            # a parent directory component
            "A. Writer/..",
            # an empty book component
            "A. Writer/",
            # past the reserved directory bound
            "A. Writer/" <> String.duplicate("x", 1030)
          ] do
        # every source names its directory, so it passes the prefix rule and
        # only the reservation shape can refuse it
        reference =
          %Source{
            staged_reference()
            | storage_directory: directory,
              source_path: directory <> "/source.mp3"
          }

        assert {:error, error} =
                 Library.accept_upload(
                   %{title: "The Long Book", author: "A. Writer"},
                   private_arguments: %{staged_source: reference}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:staged_source]
      end
    end
  end

  describe "accept_hls/1" do
    test "stores an approved playlist as a processing audiobook without a source" do
      reservation = reservation()

      assert {:ok, audiobook} =
               Library.accept_hls(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   series: "A Series",
                   source_url: "https://example.com/books/the-long-book",
                   playlist_url: "https://media.example.com/book/playlist.m3u8"
                 },
                 private_arguments: %{reservation: reservation}
               )

      assert audiobook.id == reservation.audiobook_id
      assert audiobook.storage_directory == reservation.storage_directory
      assert audiobook.acquisition_kind == :hls
      assert audiobook.playlist_url == "https://media.example.com/book/playlist.m3u8"
      assert audiobook.state == :processing
      assert audiobook.activity == nil

      # the recording is acquired later, so the record starts without a source
      assert audiobook.upload_path == nil
      assert audiobook.master_path == nil
    end

    test "requires a playlist URL" do
      assert {:error, error} =
               Library.accept_hls(
                 %{title: "The Long Book", author: "A. Writer"},
                 private_arguments: %{reservation: reservation()}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:playlist_url]
    end

    test "accepts hostname, IPv4 and IPv6 playlist URLs on the default port" do
      for playlist_url <- [
            "https://media.example.com/book/playlist.m3u8",
            "https://media.example.com:443/book/playlist.m3u8",
            "https://203.0.113.10/book/playlist.m3u8",
            "https://[2001:db8::1]/book/playlist.m3u8"
          ] do
        assert {:ok, audiobook} =
                 Library.accept_hls(
                   %{title: "The Long Book", author: "A. Writer", playlist_url: playlist_url},
                   private_arguments: %{reservation: reservation()}
                 )

        assert audiobook.playlist_url == playlist_url
      end
    end

    test "rejects an unsafe playlist URL" do
      for playlist_url <- [
            "http://media.example.com/book/playlist.m3u8",
            "https://user:password@media.example.com/book/playlist.m3u8",
            "https://media.example.com:8443/book/playlist.m3u8",
            "https:///book/playlist.m3u8",
            "https://media.example.com:bad/book/playlist.m3u8",
            "https://[unclosed",
            "not a URL",
            <<255>>,
            String.duplicate("x", 2049)
          ] do
        assert {:error, error} =
                 Library.accept_hls(
                   %{title: "The Long Book", author: "A. Writer", playlist_url: playlist_url},
                   private_arguments: %{reservation: reservation()}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:playlist_url]
      end
    end

    test "rejects an unsafe or oversized cover URL" do
      for cover_image_url <- [
            "http://covers.example.com/book.jpg",
            "https://user:password@covers.example.com/book.jpg",
            "https://covers.example.com:8443/book.jpg",
            "https:///book.jpg",
            "not a URL",
            String.duplicate("x", 2049)
          ] do
        assert {:error, error} =
                 Library.accept_hls(
                   %{
                     title: "The Long Book",
                     author: "A. Writer",
                     playlist_url: "https://media.example.com/book/playlist.m3u8",
                     cover_image_url: cover_image_url
                   },
                   private_arguments: %{reservation: reservation()}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:cover_image_url]
      end
    end

    test "an unexpected failure inside the job insert crashes the hook" do
      reservation = reservation()

      changeset =
        Ash.Changeset.for_create(
          Audiobook,
          :accept_hls,
          %{
            title: "The Long Book",
            author: "A. Writer",
            playlist_url: "https://media.example.com/book/playlist.m3u8"
          },
          private_arguments: %{reservation: reservation}
        )

      hook = List.last(changeset.after_action)

      # The insert path keeps no rescue: an unexpected dependency failure
      # crashes so the action transaction rolls back and the caller can
      # retry — a refusal would mislabel an outage as a user error. The
      # malformed identity forces the job's jsonb dump to raise.
      record = %Audiobook{id: {:malformed, :identity}}

      assert_raise Protocol.UndefinedError, fn -> hook.(changeset, record) end
    end

    test "accepts an optional cover URL on the default port" do
      cover_url = "https://covers.example.com:443/book.jpg"

      assert {:ok, audiobook} =
               Library.accept_hls(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   playlist_url: "https://media.example.com/book/playlist.m3u8",
                   cover_image_url: cover_url
                 },
                 private_arguments: %{reservation: reservation()}
               )

      assert audiobook.cover_image_url == cover_url
    end

    test "does not accept an ordinary identity, path, state, activity, master, error or kind" do
      assert {:error, error} =
               Library.accept_hls(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   playlist_url: "https://media.example.com/book/playlist.m3u8",
                   id: Ash.UUIDv7.generate(),
                   upload_path: "A. Writer/The Long Book/source.m4a",
                   storage_directory: "A. Writer/The Long Book",
                   state: :ready,
                   activity: :preparing,
                   master_path: @master_path,
                   last_error: "boom",
                   cover_error: "boom",
                   acquisition_kind: :upload
                 },
                 private_arguments: %{reservation: reservation()}
               )

      assert %Ash.Error.Invalid{} = error

      assert error |> invalid_inputs() |> Enum.sort() ==
               [
                 :acquisition_kind,
                 :activity,
                 :cover_error,
                 :id,
                 :last_error,
                 :master_path,
                 :state,
                 :storage_directory,
                 :upload_path
               ]
    end

    test "does not accept the reservation as ordinary input" do
      assert {:error, error} =
               Library.accept_hls(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 playlist_url: "https://media.example.com/book/playlist.m3u8",
                 reservation: reservation()
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:reservation]
    end

    test "requires the reservation" do
      assert {:error, error} =
               Library.accept_hls(%{
                 title: "The Long Book",
                 author: "A. Writer",
                 playlist_url: "https://media.example.com/book/playlist.m3u8"
               })

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:reservation]

      # the missing argument is the only rejection: nothing is committed,
      # nothing is enqueued and no reservation is left behind
      assert Library.list_audiobooks!().results == []
      assert Repo.aggregate(Oban.Job, :count) == 0
    end

    test "rejects a reservation that is not exactly shaped" do
      for reservation <- [
            # an extra value
            Map.put(reservation(), :extra, "boom"),
            # a missing value
            Map.delete(reservation(), :storage_directory),
            # a value that is not a string
            %{reservation() | storage_directory: 42},
            # an identity that is not a reserved one
            %{reservation() | audiobook_id: "not-an-identity"}
          ] do
        assert {:error, error} =
                 Library.accept_hls(
                   %{
                     title: "The Long Book",
                     author: "A. Writer",
                     playlist_url: "https://media.example.com/book/playlist.m3u8"
                   },
                   private_arguments: %{reservation: reservation}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:reservation]
      end
    end

    test "rejects a reservation whose identity is a valid non-v7 UUID" do
      reservation = %{reservation() | audiobook_id: Ecto.UUID.generate()}

      assert {:error, error} =
               Library.accept_hls(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   playlist_url: "https://media.example.com/book/playlist.m3u8"
                 },
                 private_arguments: %{reservation: reservation}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:reservation]
    end

    test "rejects a reservation whose directory is not a reserved author and book" do
      for directory <- [
            # a book without its author
            "The Long Book",
            # more than an author and a book
            "A. Writer/The Long Book/extra",
            # a parent directory component
            "A. Writer/..",
            # an empty book component
            "A. Writer/",
            # past the reserved directory bound
            "A. Writer/" <> String.duplicate("x", 1030)
          ] do
        reservation = %{reservation() | storage_directory: directory}

        assert {:error, error} =
                 Library.accept_hls(
                   %{
                     title: "The Long Book",
                     author: "A. Writer",
                     playlist_url: "https://media.example.com/book/playlist.m3u8"
                   },
                   private_arguments: %{reservation: reservation}
                 )

        assert %Ash.Error.Invalid{} = error
        assert invalid_inputs(error) == [:reservation]
      end
    end

    test "the upload acceptance does not accept a playlist URL" do
      assert {:error, error} =
               Library.accept_upload(
                 %{
                   title: "The Long Book",
                   author: "A. Writer",
                   playlist_url: "https://media.example.com/book/playlist.m3u8"
                 },
                 private_arguments: %{staged_source: staged_reference()}
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:playlist_url]
    end
  end

  describe "record_hls_source/1" do
    test "records the acquired source of an HLS audiobook" do
      audiobook = generate(hls_audiobook())
      reference = source_reference(audiobook)

      assert {:ok, recording} =
               Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: reference})

      assert recording.upload_path == reference.source_path
      assert recording.acquisition_kind == :hls
      assert recording.playlist_url == audiobook.playlist_url
      assert reload(recording).upload_path == reference.source_path
    end

    test "rejects a source reference that is not the typed reference" do
      audiobook = generate(hls_audiobook())

      for reference <- [
            # a plain map of the same fields is not the reference
            audiobook |> source_reference() |> Map.from_struct(),
            # an extra value on a plain map
            audiobook |> source_reference() |> Map.from_struct() |> Map.put(:extra, "boom"),
            # a missing value
            audiobook |> source_reference() |> Map.delete(:source_path),
            # a struct tag on a map with extra keys
            audiobook
            |> source_reference()
            |> Map.from_struct()
            |> Map.merge(%{__struct__: Source, extra: "boom"}),
            # a value that is not a string
            %Source{source_reference(audiobook) | storage_directory: 42},
            # no acquired source
            %Source{source_reference(audiobook) | source_path: nil},
            # not a map at all
            "A. Writer/The Long Book/source.mp3"
          ] do
        assert {:error, error} =
                 Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: reference})

        assert %Ash.Error.Invalid{} = error
        assert reload(audiobook).upload_path == nil
      end
    end

    test "the atomic callback applies the same shape and identity rules" do
      audiobook = generate(hls_audiobook())
      reference = source_reference(audiobook)

      accepted =
        Ash.Changeset.for_update(audiobook, :record_hls_source, %{}, private_arguments: %{source_reference: reference})

      assert {:atomic, %{upload_path: upload_path}} =
               RecordHlsSource.atomic(accepted, [], nil)

      assert upload_path == reference.source_path

      tagged = reference |> Map.from_struct() |> Map.put(:__struct__, Source)

      for malformed <- [
            # a plain map of the same fields is not the reference
            Map.from_struct(reference),
            # a tagged term with an extra field
            Map.put(tagged, :extra, "boom"),
            # a tagged term missing a field
            Map.delete(tagged, :source_path),
            # a real struct naming another audiobook
            %Source{reference | audiobook_id: Ash.UUIDv7.generate()},
            # a real struct naming another directory
            %Source{reference | storage_directory: "A. Writer/Another Book"},
            # a real struct naming a source outside the directory
            %Source{
              reference
              | source_path: "A. Writer/Another Book/.source-x/source.mp3"
            }
          ] do
        refused =
          Ash.Changeset.for_update(audiobook, :record_hls_source, %{},
            private_arguments: %{source_reference: malformed}
          )

        assert {:error, error} = RecordHlsSource.atomic(refused, [], nil)
        assert %Ash.Error.Changes.InvalidArgument{field: :source_reference} = error
      end

      # A valid reference on a record of the wrong acquisition kind is refused
      # by the callback's own identity check.
      upload = generate(audiobook())

      kind_refused =
        Ash.Changeset.for_update(upload, :record_hls_source, %{},
          private_arguments: %{source_reference: source_reference(upload)}
        )

      assert {:error, error} = RecordHlsSource.atomic(kind_refused, [], nil)
      assert %Ash.Error.Changes.InvalidArgument{field: :source_reference} = error
    end

    test "refuses a source of another audiobook" do
      audiobook = generate(hls_audiobook())
      foreign = source_reference(generate(hls_audiobook()))

      assert {:error, error} =
               Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: foreign})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).upload_path == nil
    end

    test "refuses a source outside the directory of the audiobook" do
      audiobook = generate(hls_audiobook())

      reference =
        audiobook
        |> source_reference()
        |> Map.put(:source_path, "A. Writer/Another Book/source.mp3")

      assert {:error, error} =
               Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: reference})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).upload_path == nil
    end

    test "refuses a source path that is not canonical" do
      audiobook = generate(hls_audiobook())

      reference =
        audiobook
        |> source_reference()
        |> Map.update!(:source_path, &(&1 <> "/../other.mp3"))

      assert {:error, error} =
               Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: reference})

      assert %Ash.Error.Invalid{} = error
      assert :upload_path in invalid_inputs(error)
      assert reload(audiobook).upload_path == nil
    end

    test "refuses the source of an upload audiobook" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.record_hls_source(audiobook, %{},
                 private_arguments: %{source_reference: source_reference(audiobook)}
               )

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).upload_path == audiobook.upload_path
    end

    test "refuses the source of an audiobook that already finished" do
      audiobook = generate(hls_audiobook())
      reference = source_reference(audiobook)

      {:ok, _ready_book} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_hls_source(audiobook, %{}, private_arguments: %{source_reference: reference})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).upload_path == nil
    end

    test "keeps the approved playlist URL and the metadata through a retry" do
      audiobook = generate(hls_audiobook())
      playlist_url = audiobook.playlist_url

      {:ok, failed} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      # the import job of the accepted book is over, so a deliberate retry can
      # start a new one
      finish_import_job(audiobook.id)

      assert {:ok, processing} = Library.retry(failed)

      assert processing.playlist_url == playlist_url
      assert processing.title == audiobook.title
      assert processing.author == audiobook.author
      assert processing.acquisition_kind == :hls
      assert processing.storage_directory == audiobook.storage_directory
      assert reload(processing).playlist_url == playlist_url
    end

    test "no update action accepts a changed playlist URL" do
      audiobook = generate(hls_audiobook())
      changed_url = "https://media.example.com/book/changed.m3u8"

      attempts = [
        fn ->
          Library.record_activity(audiobook, %{playlist_url: changed_url}, private_arguments: %{activity: :acquiring})
        end,
        fn ->
          Library.mark_failed(audiobook, %{playlist_url: changed_url}, private_arguments: %{last_error: "boom"})
        end,
        fn ->
          Library.mark_ready(audiobook, %{playlist_url: changed_url}, private_arguments: %{master_path: @master_path})
        end,
        fn ->
          Library.record_hls_source(audiobook, %{playlist_url: changed_url},
            private_arguments: %{source_reference: source_reference(audiobook)}
          )
        end
      ]

      for attempt <- attempts do
        assert {:error, error} = attempt.()
        assert %Ash.Error.Invalid{} = error
        invalid_fields = invalid_inputs(error)
        assert :playlist_url in invalid_fields
        assert reload(audiobook).playlist_url == audiobook.playlist_url
      end
    end
  end

  describe "lifecycle" do
    test "mark_ready publishes a master and keeps the source reference" do
      audiobook = generate(audiobook())

      assert {:ok, preparing} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert {:ok, ready} =
               Library.mark_ready(preparing, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
      assert ready.master_path == @master_path
      assert ready.upload_path == audiobook.upload_path
      assert ready.activity == nil

      reloaded = reload(ready)
      assert reloaded.state == :ready
      assert reloaded.activity == nil
      assert reloaded.upload_path == audiobook.upload_path
    end

    test "cover result is private, path-bound to this book, and separate from audio lifecycle" do
      cover_url = "https://covers.example.com/book.jpg"
      audiobook = generate(audiobook(cover_image_url: cover_url))
      cover_path = audiobook.storage_directory <> "/cover.jpg"

      assert {:ok, attempted} =
               Library.record_attempt_error(audiobook, %{},
                 private_arguments: %{last_error: "audio retry remains pending"}
               )

      assert {:error, public_error} =
               Library.record_cover_result(attempted, %{cover_path: cover_path, cover_error: nil})

      assert %Ash.Error.Invalid{} = public_error

      assert {:error, wrong_book_error} =
               Library.record_cover_result(attempted, %{},
                 private_arguments: %{
                   cover_path: "A. Writer/Another Book/cover.jpg",
                   cover_error: nil
                 }
               )

      assert %Ash.Error.Invalid{} = wrong_book_error

      assert {:ok, result} =
               Library.record_cover_result(attempted, %{},
                 private_arguments: %{cover_path: cover_path, cover_error: "cover unavailable"}
               )

      assert result.cover_path == cover_path
      assert result.cover_error == "cover unavailable"
      assert result.state == :processing
      assert result.last_error == "audio retry remains pending"
      assert result.cover_image_url == cover_url
      assert result.activity == nil

      assert {:ok, ready} =
               Library.mark_ready(result, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
      assert ready.cover_path == cover_path
      assert ready.cover_error == "cover unavailable"
      assert ready.cover_image_url == cover_url
      assert ready.last_error == nil
    end

    test "cover result rejects noncanonical and non-owned paths and oversized warnings" do
      audiobook = generate(audiobook())
      directory = audiobook.storage_directory

      for cover_path <- [
            "../cover.jpg",
            String.duplicate("x", 1025),
            directory <> "-other/cover.jpg",
            directory <> "/../cover.jpg"
          ] do
        assert {:error, error} =
                 Library.record_cover_result(audiobook, %{},
                   private_arguments: %{cover_path: cover_path, cover_error: nil}
                 )

        assert %Ash.Error.Invalid{} = error
        assert :cover_path in invalid_inputs(error)
      end

      assert {:error, warning_error} =
               Library.record_cover_result(audiobook, %{},
                 private_arguments: %{cover_path: nil, cover_error: String.duplicate("x", 4097)}
               )

      assert %Ash.Error.Invalid{} = warning_error
      assert :cover_error in invalid_inputs(warning_error)
    end

    test "cover result refuses failed audiobooks without changing stored cover data" do
      audiobook = generate(audiobook())
      cover_path = audiobook.storage_directory <> "/cover.jpg"

      assert {:ok, covered} =
               Library.record_cover_result(audiobook, %{},
                 private_arguments: %{cover_path: cover_path, cover_error: "first warning"}
               )

      assert {:ok, failed} =
               Library.mark_failed(covered, %{}, private_arguments: %{last_error: "audio failed"})

      assert {:error, error} =
               Library.record_cover_result(failed, %{},
                 private_arguments: %{
                   cover_path: audiobook.storage_directory <> "/replacement.jpg",
                   cover_error: "late warning"
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]

      persisted = reload(failed)
      assert persisted.state == :failed
      assert persisted.cover_path == cover_path
      assert persisted.cover_error == "first warning"
    end

    test "cover result refuses a stale processing record after ready without changing stored cover data" do
      audiobook = generate(audiobook())
      cover_path = audiobook.storage_directory <> "/cover.jpg"

      assert {:ok, covered} =
               Library.record_cover_result(audiobook, %{},
                 private_arguments: %{cover_path: cover_path, cover_error: "first warning"}
               )

      assert {:ok, ready} =
               Library.mark_ready(covered, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_cover_result(covered, %{},
                 private_arguments: %{
                   cover_path: audiobook.storage_directory <> "/replacement.jpg",
                   cover_error: "late warning"
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]

      persisted = reload(ready)
      assert persisted.state == :ready
      assert persisted.master_path == @master_path
      assert persisted.cover_path == cover_path
      assert persisted.cover_error == "first warning"
    end

    test "mark_ready clears the error of an earlier attempt" do
      audiobook = generate(audiobook())

      assert {:ok, attempted} =
               Library.record_attempt_error(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert attempted.last_error == "boom"

      assert {:ok, ready} =
               Library.mark_ready(attempted, %{}, private_arguments: %{master_path: @master_path})

      assert ready.last_error == nil
      assert reload(ready).last_error == nil
    end

    test "mark_ready refuses a master reference that is not canonical" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: "A. Writer/./x.m4a"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:master_path]
      assert reload(audiobook).state == :processing
    end

    test "mark_ready is refused without the trusted internal path" do
      audiobook = generate(audiobook())

      assert {:error, error} = Library.mark_ready(audiobook, %{master_path: @master_path})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.mark_ready(audiobook, %{})
      assert %Ash.Error.Invalid{} = error

      assert reload(audiobook).state == :processing
    end

    test "mark_ready refuses a master reference that leaves the storage root" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: "/tmp/T.m4a"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :processing
      assert reload(audiobook).master_path == nil
    end

    test "mark_ready does not look at the filesystem" do
      audiobook = generate(audiobook())

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
    end

    test "mark_failed records the error and keeps the source reference" do
      audiobook = generate(audiobook())

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "ffmpeg failed"})

      assert failed.state == :failed
      assert failed.last_error == "ffmpeg failed"
      assert failed.upload_path == audiobook.upload_path
    end

    test "retry starts a new attempt without touching approved metadata" do
      approved_url = "https://covers.example.com/book.jpg"
      audiobook = generate(audiobook(cover_image_url: approved_url))
      cover_path = audiobook.storage_directory <> "/cover.jpg"

      {:ok, covered} =
        Library.record_cover_result(audiobook, %{},
          private_arguments: %{cover_path: cover_path, cover_error: "cover warning"}
        )

      {:ok, failed} =
        Library.mark_failed(covered, %{}, private_arguments: %{last_error: "boom"})

      # the acceptance of the generated book started an import job, and the
      # test owns its state: a deliberate retry needs the old job to be over
      finish_import_job(audiobook.id)

      changed_url = "https://covers.example.com/changed.jpg"

      assert {:error, mutation_error} =
               Library.retry(failed, %{cover_image_url: changed_url})

      assert %Ash.Error.Invalid{} = mutation_error
      assert :cover_image_url in invalid_inputs(mutation_error)
      assert reload(failed).state == :failed
      assert reload(failed).cover_image_url == approved_url

      assert {:ok, processing} = Library.retry(failed)

      assert processing.state == :processing
      assert processing.last_error == nil
      assert processing.upload_path == audiobook.upload_path
      assert processing.title == audiobook.title
      assert processing.author == audiobook.author
      assert processing.series == audiobook.series
      assert processing.source_url == audiobook.source_url
      assert processing.cover_image_url == approved_url
      assert processing.cover_path == cover_path
      assert processing.cover_error == "cover warning"
      assert processing.storage_directory == audiobook.storage_directory
      assert processing.acquisition_kind == :upload

      persisted = reload(processing)
      assert persisted.id == audiobook.id
      assert persisted.title == audiobook.title
      assert persisted.author == audiobook.author
      assert persisted.storage_directory == audiobook.storage_directory
      assert persisted.acquisition_kind == :upload
      assert persisted.upload_path == audiobook.upload_path
      assert persisted.state == :processing
      assert persisted.last_error == nil
      assert persisted.activity == nil
      assert persisted.cover_image_url == approved_url
      assert persisted.cover_path == cover_path
      assert persisted.cover_error == "cover warning"

      jobs =
        Oban.Job
        |> where([job], job.args["audiobook_id"] == ^audiobook.id)
        |> Repo.all()

      assert Enum.count(jobs) == 2
      assert Enum.count(jobs, &(&1.state == "available")) == 1
    end

    test "no update action accepts a changed approved cover URL" do
      approved_url = "https://covers.example.com/original.jpg"
      changed_url = "https://covers.example.com/changed.jpg"
      audiobook = generate(audiobook(cover_image_url: approved_url))
      cover_path = audiobook.storage_directory <> "/cover.jpg"

      attempts = [
        fn ->
          Library.record_cover_result(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{cover_path: cover_path, cover_error: "warning"}
          )
        end,
        fn ->
          Library.record_activity(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{activity: :preparing}
          )
        end,
        fn ->
          Library.mark_failed(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{last_error: "audio failed"}
          )
        end,
        fn ->
          Library.record_attempt_error(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{last_error: "retrying"}
          )
        end,
        fn ->
          Library.record_artwork_warning(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{cover_error: "warning"}
          )
        end,
        fn ->
          Library.mark_ready(audiobook, %{cover_image_url: changed_url},
            private_arguments: %{master_path: @master_path}
          )
        end
      ]

      for attempt <- attempts do
        assert {:error, error} = attempt.()
        assert %Ash.Error.Invalid{} = error
        invalid_fields = invalid_inputs(error)
        assert :cover_image_url in invalid_fields
        assert reload(audiobook).cover_image_url == approved_url
      end
    end

    test "no lifecycle action accepts metadata or a master reference" do
      audiobook = generate(audiobook())

      for action <- [
            :record_activity,
            :mark_failed,
            :retry,
            :record_attempt_error,
            :record_artwork_warning
          ] do
        assert {:error, error} = apply(Library, action, [audiobook, %{title: "Another title"}])
        assert %Ash.Error.Invalid{} = error
      end

      assert {:error, error} = Library.mark_ready(audiobook, %{master_path: @master_path})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.clear_upload_source(audiobook, %{upload_path: "other.m4a"})
      assert %Ash.Error.Invalid{} = error
    end

    test "does not accept the private arguments as ordinary input" do
      audiobook = generate(audiobook())

      assert {:error, error} = Library.record_activity(audiobook, %{activity: :preparing})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.mark_failed(audiobook, %{last_error: "boom"})
      assert %Ash.Error.Invalid{} = error

      assert {:error, error} = Library.record_artwork_warning(audiobook, %{cover_error: "boom"})
      assert %Ash.Error.Invalid{} = error

      assert reload(audiobook).activity == nil
      assert reload(audiobook).last_error == nil
      assert reload(audiobook).cover_error == nil
    end

    test "record_activity stores the current activity" do
      audiobook = generate(audiobook())

      assert {:ok, book} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert book.activity == :preparing
      assert book.state == :processing
    end

    test "record_activity is refused when the audiobook already finished" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, _ready_book} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_activity(stale, %{}, private_arguments: %{activity: :verifying})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).activity == nil
    end

    test "record_activity is refused when the audiobook already failed" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, _failed_book} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:error, error} =
               Library.record_activity(stale, %{}, private_arguments: %{activity: :verifying})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).activity == nil
    end

    test "record_activity only accepts known activities" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :sleeping})

      assert %Ash.Error.Invalid{} = error
    end
  end

  describe "record_import_stage/1" do
    test "records a fixed observation with a write timestamp" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)

      assert {:ok, observed} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :preparing,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: attempted_at
                 }
               )

      assert %{
               "stage" => "preparing",
               "job_id" => 42,
               "attempt" => 1,
               "attempted_at" => attempted_at_text,
               "reached_at" => reached_at
             } = observed.import_stage

      assert attempted_at_text == DateTime.to_iso8601(attempted_at)
      assert is_binary(reached_at)
      assert String.match?(reached_at, ~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z$/)
      assert {:ok, _time, _offset} = DateTime.from_iso8601(reached_at)
      assert reload(audiobook).import_stage == observed.import_stage
    end

    test "accepts its identity only as private typed input" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)

      assert {:error, public_error} =
               Library.record_import_stage(audiobook, %{
                 stage: :preparing,
                 job_id: 42,
                 attempt: 1,
                 attempted_at: attempted_at
               })

      assert %Ash.Error.Invalid{} = public_error
      assert reload(audiobook).import_stage == nil

      for private_arguments <- [
            %{stage: "preparing", job_id: 42, attempt: 1, attempted_at: attempted_at},
            %{stage: :preparing, job_id: "42", attempt: 1, attempted_at: attempted_at},
            %{stage: :preparing, job_id: 42, attempt: 0, attempted_at: attempted_at},
            %{stage: :preparing, job_id: 42, attempt: 1}
          ] do
        assert {:error, error} =
                 Library.record_import_stage(audiobook, %{}, private_arguments: private_arguments)

        assert %Ash.Error.Invalid{} = error
        assert reload(audiobook).import_stage == nil
      end
    end

    test "rejects an unknown stage" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :finished,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: DateTime.utc_now()
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert :stage in invalid_inputs(error)
      assert reload(audiobook).import_stage == nil
    end

    test "an identical observation keeps its original write timestamp" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)
      identity = %{stage: :encoding, job_id: 42, attempt: 1, attempted_at: attempted_at}

      assert {:ok, first} =
               Library.record_import_stage(audiobook, %{}, private_arguments: identity)

      original_time = "2024-01-02T03:04:05.123456Z"
      original = Map.put(first.import_stage, "reached_at", original_time)
      replace_import_stage(audiobook, original)

      assert {:ok, duplicate} =
               Library.record_import_stage(audiobook, %{}, private_arguments: identity)

      assert duplicate.import_stage == original
      assert reload(audiobook).import_stage == original
    end

    test "a duplicate observation replaces a malformed stored snapshot" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)
      attempted_at_text = DateTime.to_iso8601(attempted_at)
      identity = %{stage: :encoding, job_id: 42, attempt: 1, attempted_at: attempted_at}

      malformed = [
        %{
          "stage" => "encoding",
          "job_id" => "42",
          "attempt" => "1",
          "attempted_at" => attempted_at_text,
          "reached_at" => "2024-01-02T03:04:05.123456Z"
        },
        %{
          "stage" => "encoding",
          "job_id" => 42,
          "attempt" => 1,
          "attempted_at" => attempted_at_text
        },
        %{
          "stage" => "encoding",
          "job_id" => 42,
          "attempt" => 1,
          "attempted_at" => attempted_at_text,
          "reached_at" => "2026-02-30T12:00:00.123456Z"
        },
        %{
          "stage" => "encoding",
          "job_id" => 42,
          "attempt" => 1,
          "attempted_at" => attempted_at_text,
          "reached_at" => "2016-12-31T23:59:60.000000Z"
        },
        %{
          "stage" => "encoding",
          "job_id" => 42,
          "attempt" => 1,
          "attempted_at" => attempted_at_text,
          "reached_at" => "2026-01-01T24:00:00.000000Z"
        }
      ]

      for snapshot <- malformed do
        replace_import_stage(audiobook, snapshot)

        assert {:ok, observed} =
                 Library.record_import_stage(audiobook, %{}, private_arguments: identity)

        assert observed.import_stage["job_id"] == 42
        assert observed.import_stage["attempt"] == 1
        assert is_binary(observed.import_stage["reached_at"])
        assert {:ok, _reached_at, 0} = DateTime.from_iso8601(observed.import_stage["reached_at"])
        assert reload(audiobook).import_stage == observed.import_stage

        Oban.Job
        |> where([job], job.args["audiobook_id"] == ^audiobook.id)
        |> Repo.delete_all()

        assert {:ok, progress} = Library.import_progress(audiobook.id)
        assert progress.stage == :encoding
      end
    end

    test "malformed stored history never blocks or breaks a fresh observation" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)
      attempted_at_text = DateTime.to_iso8601(attempted_at)

      malformed = [
        %{"stage" => "encoding", "job_id" => "not-a-number", "attempt" => 1},
        %{
          "stage" => "encoding",
          "job_id" => 42,
          "attempt" => [1],
          "attempted_at" => attempted_at
        },
        %{"stage" => "encoding", "job_id" => 42, "attempt" => 1, "attempted_at" => 42},
        %{
          "stage" => "encoding",
          "job_id" => "43",
          "attempt" => "1",
          "attempted_at" => attempted_at_text,
          "reached_at" => attempted_at_text
        },
        %{
          "stage" => "encoding",
          "job_id" => 43,
          "attempt" => 1,
          "attempted_at" => "2026-02-30T12:00:00.123456Z",
          "reached_at" => attempted_at_text
        },
        %{
          "stage" => "encoding",
          "job_id" => 43,
          "attempt" => 1,
          "attempted_at" => attempted_at_text
        }
      ]

      for snapshot <- malformed do
        replace_import_stage(audiobook, snapshot)

        assert {:ok, observed} =
                 Library.record_import_stage(audiobook, %{},
                   private_arguments: %{
                     stage: :preparing,
                     job_id: 42,
                     attempt: 1,
                     attempted_at: attempted_at
                   }
                 )

        assert observed.import_stage["stage"] == "preparing"
        assert reload(audiobook).import_stage == observed.import_stage
      end
    end

    test "rejects an identity older than the recorded attempt" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)

      assert {:ok, current} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :encoding,
                   job_id: 42,
                   attempt: 2,
                   attempted_at: attempted_at
                 }
               )

      for stale_identity <- [
            %{stage: :checking_candidate, job_id: 41, attempt: 3, attempted_at: attempted_at},
            %{stage: :checking_candidate, job_id: 42, attempt: 1, attempted_at: attempted_at},
            %{
              stage: :checking_candidate,
              job_id: 42,
              attempt: 2,
              attempted_at: DateTime.add(attempted_at, -1, :second)
            }
          ] do
        assert {:error, error} =
                 Library.record_import_stage(audiobook, %{}, private_arguments: stale_identity)

        assert %Ash.Error.Invalid{} = error
        assert reload(audiobook).import_stage == current.import_stage
      end
    end

    test "refuses a stale writer after a terminal state" do
      audiobook = generate(audiobook())
      attempted_at = DateTime.utc_now(:microsecond)

      assert {:ok, observed} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :checking_published,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: attempted_at
                 }
               )

      assert {:ok, ready} =
               Library.mark_ready(observed, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_import_stage(observed, %{},
                 private_arguments: %{
                   stage: :publishing,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: attempted_at
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert :state in invalid_inputs(error)

      persisted = reload(ready)
      assert persisted.import_stage == observed.import_stage
      assert persisted.import_finished_at == ready.import_finished_at
    end

    test "a retryable attempt error keeps the last witnessed milestone" do
      audiobook = generate(audiobook())

      assert {:ok, observed} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :encoding,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: DateTime.utc_now()
                 }
               )

      assert {:ok, errored} =
               Library.record_attempt_error(observed, %{}, private_arguments: %{last_error: "boom"})

      assert errored.activity == nil
      assert errored.import_stage == observed.import_stage
      assert reload(audiobook).import_stage == observed.import_stage
    end

    test "finish time is unaffected by source cleanup" do
      audiobook = generate(audiobook())

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert %DateTime{} = ready.import_finished_at

      assert {:ok, cleared} = Library.clear_upload_source(ready)
      assert cleared.import_finished_at == ready.import_finished_at
      assert reload(ready).import_finished_at == ready.import_finished_at
    end

    test "cover writes do not finish the import" do
      audiobook = generate(audiobook())

      assert {:ok, covered} =
               Library.record_cover_result(audiobook, %{},
                 private_arguments: %{
                   cover_path: audiobook.storage_directory <> "/cover.jpg",
                   cover_error: nil
                 }
               )

      assert covered.import_finished_at == nil
      assert reload(audiobook).import_finished_at == nil
    end

    test "manual retry clears the observation and finish time only when it commits" do
      audiobook = generate(audiobook())

      assert {:ok, observed} =
               Library.record_import_stage(audiobook, %{},
                 private_arguments: %{
                   stage: :checking_published,
                   job_id: 42,
                   attempt: 1,
                   attempted_at: DateTime.utc_now()
                 }
               )

      assert {:ok, failed} =
               Library.mark_failed(observed, %{}, private_arguments: %{last_error: "boom"})

      assert failed.import_stage == observed.import_stage
      assert %DateTime{} = failed.import_finished_at

      # The acceptance job is still active, so the retry is refused and its
      # transition is rolled back with the observation fields untouched.
      assert {:error, error} = Library.retry(failed)
      assert %Ash.Error.Invalid{} = error

      refused = reload(failed)
      assert refused.state == :failed
      assert refused.import_stage == failed.import_stage
      assert refused.import_finished_at == failed.import_finished_at

      finish_import_job(audiobook.id)

      assert {:ok, processing} = Library.retry(failed)
      assert processing.state == :processing
      assert processing.import_stage == nil
      assert processing.import_finished_at == nil

      persisted = reload(processing)
      assert persisted.import_stage == nil
      assert persisted.import_finished_at == nil
    end
  end

  describe "the announcement topics" do
    test "the audiobook topic is the publication prefix, the id and the delimiter" do
      audiobook = generate(audiobook())

      assert Library.audiobook_topic(audiobook.id) == {:ok, "audiobook:" <> audiobook.id}
      assert Library.audiobook_topic!(audiobook.id) == "audiobook:" <> audiobook.id
    end

    test "the library topic is the publication prefix, the literal and the delimiter" do
      assert Library.library_topic() == {:ok, "audiobook:library"}
      assert Library.library_topic!() == "audiobook:library"
    end

    test "the audiobook topic refuses a missing or unparseable id" do
      assert {:error, %Ash.Error.Invalid{}} = Library.audiobook_topic(nil)
      assert {:error, %Ash.Error.Invalid{}} = Library.audiobook_topic("not-an-id")
      assert_raise Ash.Error.Invalid, fn -> Library.audiobook_topic!("not-an-id") end
    end
  end

  describe "the announcement of a change" do
    test "announces a committed change on the topic of the audiobook" do
      audiobook = generate(audiobook(title: "Announced Book"))

      # the test listens to the topic of the audiobook through the same
      # subscription the pages use
      audiobook.id
      |> Library.audiobook_topic!()
      |> Endpoint.subscribe()

      assert {:ok, _updated} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert_receive %Phoenix.Socket.Broadcast{topic: topic, event: event, payload: payload},
                     1_000

      # the announcement names the audiobook and its change, and it carries
      # nothing else: no file reference and no diagnostic
      assert topic == Library.audiobook_topic!(audiobook.id)
      assert event == "record_activity"
      assert payload == %{audiobook_id: audiobook.id}
    end

    test "announces a committed create and update on the topic of the library" do
      # the test listens to the topic of the whole library
      Endpoint.subscribe(Library.library_topic!())

      assert {:ok, audiobook} =
               Library.accept_upload(
                 %{title: "Library Book", author: "A. Writer"},
                 private_arguments: %{staged_source: staged_reference()}
               )

      # the create is announced on the library topic; other tests may
      # announce their own audiobooks there, so the id is pinned
      id = audiobook.id

      assert_receive %Phoenix.Socket.Broadcast{
                       topic: topic,
                       event: event,
                       payload: %{audiobook_id: ^id} = payload
                     },
                     1_000

      assert topic == Library.library_topic!()
      assert event == "accept_upload"
      assert payload == %{audiobook_id: audiobook.id}

      assert {:ok, _updated} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      # and so is a later update of the record
      assert_receive %Phoenix.Socket.Broadcast{
                       topic: update_topic,
                       event: update_event,
                       payload: %{audiobook_id: ^id}
                     },
                     1_000

      assert update_topic == Library.library_topic!()
      assert update_event == "record_activity"
    end

    test "a change reaches only the topic of the changed audiobook" do
      audiobook = generate(audiobook(title: "Own Book"))
      other = generate(audiobook(title: "Foreign Book"))

      # the test listens to the topic of the first audiobook only
      audiobook.id
      |> Library.audiobook_topic!()
      |> Endpoint.subscribe()

      # a change of another audiobook is announced on its own topic, so it
      # never reaches this subscription
      assert {:ok, _updated} =
               Library.record_activity(other, %{}, private_arguments: %{activity: :preparing})

      refute_receive %Phoenix.Socket.Broadcast{}, 200

      # a change of the audiobook itself does reach it
      assert {:ok, _updated} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :verifying})

      assert_receive %Phoenix.Socket.Broadcast{topic: topic, payload: payload}, 1_000
      assert topic == Library.audiobook_topic!(audiobook.id)
      assert payload == %{audiobook_id: audiobook.id}
    end

    test "announces nothing when the change was refused" do
      audiobook = generate(audiobook(title: "Refused Book"))

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      # the test listens to the topic of the audiobook
      failed.id
      |> Library.audiobook_topic!()
      |> Endpoint.subscribe()

      # a failed audiobook cannot become ready, so the change is rolled back
      assert {:error, _error} =
               Library.mark_ready(failed, %{}, private_arguments: %{master_path: @master_path})

      # a change that did not commit announces nothing, so an uncommitted
      # lifecycle is never announced as a committed one
      refute_receive %Phoenix.Socket.Broadcast{}, 200
    end
  end

  describe "the retained source reference" do
    test "a ready audiobook can clear its source reference" do
      audiobook = generate(audiobook())

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert ready.upload_path == audiobook.upload_path

      assert {:ok, cleared} = Library.clear_upload_source(ready)

      assert cleared.state == :ready
      assert cleared.upload_path == nil
      assert cleared.master_path == @master_path
      assert reload(cleared).upload_path == nil
    end

    test "a processing audiobook cannot clear its source reference" do
      audiobook = generate(audiobook())

      assert {:error, error} = Library.clear_upload_source(audiobook)

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]
      assert reload(audiobook).upload_path == audiobook.upload_path
    end

    test "a failed audiobook cannot clear its source reference" do
      audiobook = generate(audiobook())

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:error, error} = Library.clear_upload_source(failed)

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]
      assert reload(failed).upload_path == audiobook.upload_path
    end

    test "a stale ready record cannot clear the source reference of a processing audiobook" do
      audiobook = generate(audiobook())

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      # Test-only adjustment: the stored row is processing again, so only the
      # persisted state can refuse the stale ready record.
      Repo.query!("UPDATE audiobooks SET state = 'processing' WHERE id = $1", [
        Ecto.UUID.dump!(ready.id)
      ])

      assert {:error, error} = Library.clear_upload_source(ready)

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]
      assert reload(ready).upload_path == audiobook.upload_path
    end

    test "clearing the source reference keeps the approved metadata and the directory" do
      audiobook = generate(audiobook())

      assert {:ok, ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:ok, cleared} = Library.clear_upload_source(ready)

      assert cleared.title == audiobook.title
      assert cleared.author == audiobook.author
      assert cleared.series == audiobook.series
      assert cleared.source_url == audiobook.source_url
      assert cleared.storage_directory == audiobook.storage_directory
      assert cleared.acquisition_kind == :upload
    end
  end

  describe "a recorded attempt error" do
    test "records the error and clears the activity while processing" do
      audiobook = generate(audiobook())

      assert {:ok, preparing} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert {:ok, book} =
               Library.record_attempt_error(preparing, %{}, private_arguments: %{last_error: "boom"})

      assert book.state == :processing
      assert book.last_error == "boom"
      assert book.activity == nil
      assert book.upload_path == audiobook.upload_path

      reloaded = reload(book)
      assert reloaded.last_error == "boom"
      assert reloaded.activity == nil
    end

    test "keeps the approved metadata and the directory" do
      audiobook = generate(audiobook())

      assert {:ok, book} =
               Library.record_attempt_error(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert book.title == audiobook.title
      assert book.author == audiobook.author
      assert book.series == audiobook.series
      assert book.source_url == audiobook.source_url
      assert book.storage_directory == audiobook.storage_directory
      assert book.master_path == nil
    end

    test "is refused for a failed audiobook" do
      audiobook = generate(audiobook())

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:error, error} =
               Library.record_attempt_error(failed, %{}, private_arguments: %{last_error: "again"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]
      assert reload(failed).state == :failed
      assert reload(failed).last_error == "boom"
    end

    test "cannot downgrade a ready audiobook" do
      audiobook = generate(audiobook())
      stale = audiobook

      assert {:ok, _ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_attempt_error(stale, %{}, private_arguments: %{last_error: "late failure"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]

      reloaded = reload(stale)
      assert reloaded.state == :ready
      assert reloaded.last_error == nil
    end

    test "does not accept the error as ordinary input" do
      audiobook = generate(audiobook())

      assert {:error, error} = Library.record_attempt_error(audiobook, %{last_error: "boom"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).last_error == nil
    end

    test "refuses an unbounded error" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.record_attempt_error(audiobook, %{},
                 private_arguments: %{
                   last_error: String.duplicate("x", 4097)
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).last_error == nil
    end
  end

  describe "a recorded artwork warning" do
    test "records the warning while processing" do
      audiobook = generate(audiobook())

      assert {:ok, preparing} =
               Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

      assert {:ok, book} =
               Library.record_artwork_warning(preparing, %{}, private_arguments: %{cover_error: "artwork unsupported"})

      assert book.state == :processing
      assert book.cover_error == "artwork unsupported"
      assert book.last_error == nil
      assert book.activity == :preparing
      assert book.upload_path == audiobook.upload_path

      reloaded = reload(book)
      assert reloaded.cover_error == "artwork unsupported"
    end

    test "keeps the approved metadata and the directory" do
      audiobook = generate(audiobook())

      assert {:ok, book} =
               Library.record_artwork_warning(audiobook, %{}, private_arguments: %{cover_error: "artwork unsupported"})

      assert book.title == audiobook.title
      assert book.author == audiobook.author
      assert book.series == audiobook.series
      assert book.source_url == audiobook.source_url
      assert book.storage_directory == audiobook.storage_directory
      assert book.master_path == nil
    end

    test "survives a ready audiobook and stays separate from the audio error" do
      audiobook = generate(audiobook())

      assert {:ok, attempted} =
               Library.record_attempt_error(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:ok, warned} =
               Library.record_artwork_warning(attempted, %{}, private_arguments: %{cover_error: "artwork unsupported"})

      assert {:ok, ready} =
               Library.mark_ready(warned, %{}, private_arguments: %{master_path: @master_path})

      assert ready.state == :ready
      assert ready.last_error == nil
      assert ready.cover_error == "artwork unsupported"

      reloaded = reload(ready)
      assert reloaded.last_error == nil
      assert reloaded.cover_error == "artwork unsupported"
    end

    test "is refused for a failed audiobook" do
      audiobook = generate(audiobook())

      assert {:ok, failed} =
               Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert {:error, error} =
               Library.record_artwork_warning(failed, %{}, private_arguments: %{cover_error: "artwork unsupported"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]
      assert reload(failed).state == :failed
      assert reload(failed).cover_error == nil
    end

    test "cannot downgrade a ready audiobook" do
      audiobook = generate(audiobook())
      stale = audiobook

      assert {:ok, _ready} =
               Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.record_artwork_warning(stale, %{}, private_arguments: %{cover_error: "late warning"})

      assert %Ash.Error.Invalid{} = error
      assert invalid_inputs(error) == [:state]

      reloaded = reload(stale)
      assert reloaded.state == :ready
      assert reloaded.cover_error == nil
    end

    test "does not accept the warning as ordinary input" do
      audiobook = generate(audiobook())

      assert {:error, error} = Library.record_artwork_warning(audiobook, %{cover_error: "boom"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).cover_error == nil
    end

    test "refuses an unbounded warning" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.record_artwork_warning(audiobook, %{},
                 private_arguments: %{
                   cover_error: String.duplicate("x", 4097)
                 }
               )

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).cover_error == nil
    end
  end

  describe "stale records" do
    test "mark_ready refuses a record whose persisted state already changed" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, _failed_book} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      assert stale.state == :processing
      assert reload(stale).state == :failed

      assert {:error, error} =
               Library.mark_ready(stale, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :failed
      assert reload(audiobook).master_path == nil
    end

    test "mark_failed refuses a record whose persisted state already changed" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, _ready_book} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_failed(stale, %{}, private_arguments: %{last_error: "boom"})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :ready
      assert reload(audiobook).last_error == nil
    end

    test "retry refuses a record whose persisted state already changed" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, failed} =
        Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "boom"})

      # the acceptance of the generated book started an import job, and the
      # test owns its state: a deliberate retry needs the old job to be over
      finish_import_job(audiobook.id)

      {:ok, _retried_book} = Library.retry(failed)

      assert {:error, error} = Library.retry(stale)
      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :processing
    end

    test "a completed audiobook cannot be completed twice" do
      audiobook = generate(audiobook())
      stale = audiobook

      {:ok, _ready_book} =
        Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_ready(stale, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(audiobook).state == :ready
    end
  end

  describe "collisions" do
    test "two audiobooks cannot reserve the same storage directory" do
      audiobook = generate(audiobook())

      assert {:error, error} =
               Library.accept_upload(
                 %{title: "Another Book", author: "A. Writer"},
                 private_arguments: %{
                   staged_source: %Source{
                     staged_reference()
                     | storage_directory: audiobook.storage_directory,
                       source_path:
                         audiobook.storage_directory <>
                           "/.source-#{Ash.UUIDv7.generate()}/source.mp3"
                   }
                 }
               )

      assert %Ash.Error.Invalid{} = error
    end

    test "two audiobooks cannot publish the same master" do
      first = generate(audiobook())
      second = generate(audiobook())

      {:ok, _ready_book} =
        Library.mark_ready(first, %{}, private_arguments: %{master_path: @master_path})

      assert {:error, error} =
               Library.mark_ready(second, %{}, private_arguments: %{master_path: @master_path})

      assert %Ash.Error.Invalid{} = error
      assert reload(second).state == :processing
    end
  end

  describe "reads" do
    test "lists and reads audiobooks" do
      audiobook = generate(audiobook())

      assert %Ash.Page.Offset{results: [listed]} = Library.list_audiobooks!()
      assert listed.id == audiobook.id

      assert fetched = Library.get_audiobook!(audiobook.id)
      assert fetched.id == audiobook.id
    end

    test "returns a bounded offset page, newest first" do
      first = generate(audiobook())
      second = generate(audiobook())

      # Test-only adjustment: give the older book the newest timestamp so
      # the inserted_at ordering, not the id ordering, produces the result.
      Repo.query!("UPDATE audiobooks SET inserted_at = $1 WHERE id = $2", [
        ~N[2030-01-01 00:00:00],
        Ecto.UUID.dump!(first.id)
      ])

      assert %Ash.Page.Offset{limit: 20, offset: 0, count: nil, more?: false} =
               page = Library.list_audiobooks!()

      assert Enum.map(page.results, & &1.id) == [first.id, second.id]
    end

    test "orders equal timestamps deterministically" do
      books = for _index <- 1..3, do: generate(audiobook())

      # Test-only adjustment: give every fixture the same timestamp so the
      # id tie-breaker has to order them.
      Repo.query!("UPDATE audiobooks SET inserted_at = $1", [~N[2026-01-01 00:00:00]])

      expected = books |> Enum.map(& &1.id) |> Enum.sort(:desc)

      page = Library.list_audiobooks!()
      assert Enum.map(page.results, & &1.id) == expected
      assert Enum.map(Library.list_audiobooks!().results, & &1.id) == expected
    end

    test "walks adjacent pages without overlap" do
      for _index <- 1..5, do: generate(audiobook())

      all_ids = Enum.map(Library.list_audiobooks!().results, & &1.id)
      assert Enum.count(all_ids) == 5

      first = Library.list_audiobooks!(page: [limit: 2])
      second = Library.list_audiobooks!(page: [limit: 2, offset: 2])
      third = Library.list_audiobooks!(page: [limit: 2, offset: 4])

      walked = Enum.map(first.results ++ second.results ++ third.results, & &1.id)
      assert walked == all_ids
      assert first.more?
      assert second.more?
      refute third.more?
    end

    test "reaching past the last page returns an empty page" do
      generate(audiobook())

      page = Library.list_audiobooks!(page: [limit: 20, offset: 20])

      assert page.results == []
      refute page.more?
    end

    test "an empty library returns an empty page" do
      assert %Ash.Page.Offset{results: []} = Library.list_audiobooks!()
    end

    test "a default read stops at twenty audiobooks" do
      for _index <- 1..21, do: generate(audiobook())

      page = Library.list_audiobooks!()

      assert page.limit == 20
      assert Enum.count(page.results) == 20
      assert page.more?
    end

    test "an oversize page request is clamped to fifty" do
      for _index <- 1..55, do: generate(audiobook())

      page = Library.list_audiobooks!(page: [limit: 100])

      assert page.limit == 50
      assert Enum.count(page.results) == 50
      assert page.more?
    end

    test "pagination cannot be disabled" do
      generate(audiobook())

      assert {:error, %Ash.Error.Invalid{}} = Library.list_audiobooks(page: false)
    end

    test "does not offer a generic update" do
      actions = Ash.Resource.Info.actions(Audiobook)

      assert Enum.map(actions, & &1.name) == [
               :accept_upload,
               :accept_hls,
               :accept_hls_submission,
               :cleanup_rejected_upload,
               :cleanup_rejected_hls,
               :read,
               :list,
               :record_activity,
               :record_import_stage,
               :mark_ready,
               :mark_failed,
               :retry,
               :clear_upload_source,
               :record_attempt_error,
               :record_cover_result,
               :record_artwork_warning,
               :record_hls_source,
               :execution_status,
               :import_progress,
               :ready_master,
               :master_download,
               :probed_master,
               :save_chapters,
               :restore_original,
               :restore_original_status,
               :cover_read,
               :audiobook_topic,
               :library_topic
             ]

      # The generic actions read the transient execution status, resolve the
      # owned ready-master reference, serve the owned ready master or saved
      # cover by ID, start or read chapter-file operations, name the
      # announcement topics, and clean up a rejected acceptance through its
      # private reference or reservation.
      generic = Enum.filter(actions, &(&1.type == :action))

      assert Enum.map(generic, & &1.name) == [
               :cleanup_rejected_upload,
               :cleanup_rejected_hls,
               :execution_status,
               :import_progress,
               :ready_master,
               :master_download,
               :probed_master,
               :save_chapters,
               :restore_original,
               :restore_original_status,
               :cover_read,
               :audiobook_topic,
               :library_topic
             ]

      # The generic actions take the audiobook ID or nothing at all, and
      # nothing else a caller could choose. The master and cleanup actions
      # also take the trusted storage root, the probed master takes its
      # trusted probe, and the cleanup actions take the private reference
      # or reservation, which are private arguments.
      assert Enum.map(generic, fn action ->
               {action.name, Enum.map(action.arguments, &{&1.name, &1.public?})}
             end) == [
               {:cleanup_rejected_upload, [{:reference, false}, {:storage_root, false}]},
               {:cleanup_rejected_hls, [{:reservation, false}, {:storage_root, false}]},
               {:execution_status, [{:audiobook_id, true}]},
               {:import_progress, [{:audiobook_id, true}]},
               {:ready_master, [{:audiobook_id, true}, {:storage_root, false}]},
               {:master_download, [{:audiobook_id, true}, {:storage_root, false}]},
               {:probed_master, [{:audiobook_id, true}, {:storage_root, false}, {:probe, false}]},
               {:save_chapters, [{:audiobook_id, true}, {:storage_root, false}]},
               {:restore_original, [{:audiobook_id, true}, {:storage_root, false}]},
               {:restore_original_status, [{:audiobook_id, true}, {:storage_root, false}]},
               {:cover_read, [{:audiobook_id, true}, {:storage_root, false}]},
               {:audiobook_topic, [{:audiobook_id, true}]},
               {:library_topic, []}
             ]

      refute Enum.any?(actions, &(&1.type == :destroy))
    end
  end

  describe "known values" do
    test "the resource declares the known states, acquisition kinds and activities" do
      assert known_values(:state) == [:failed, :processing, :ready]
      assert known_values(:acquisition_kind) == [:hls, :upload]
      assert known_values(:activity) == [:acquiring, :preparing, :verifying]
    end
  end

  defp reload(audiobook), do: Library.get_audiobook!(audiobook.id)

  # The test owns this directly stored snapshot: it is the valid observation
  # whose timestamp must survive an identical write.
  defp replace_import_stage(audiobook, snapshot) do
    Repo.query!("UPDATE audiobooks SET import_stage = $1::jsonb WHERE id = $2", [
      snapshot,
      Ecto.UUID.dump!(audiobook.id)
    ])
  end

  # The import job of an accepted book is over. The test owns the state of
  # that job, so a deliberate retry can start a new one.
  defp finish_import_job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  # A staged reference is the typed source reference of a staged source, but
  # names no file.
  defp staged_reference do
    directory = "A. Writer/The Long Book #{System.unique_integer([:positive])}"

    %Source{
      audiobook_id: Ash.UUIDv7.generate(),
      storage_directory: directory,
      source_path: "#{directory}/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }
  end

  # A reservation has the shape of a reserved identity, but names no
  # directory on disk.
  defp reservation do
    directory = "A. Writer/The Long Book #{System.unique_integer([:positive])}"

    %{audiobook_id: Ash.UUIDv7.generate(), storage_directory: directory}
  end

  # A source reference is the typed reference of an acquired source of one
  # audiobook.
  defp source_reference(audiobook) do
    %Source{
      audiobook_id: audiobook.id,
      storage_directory: audiobook.storage_directory,
      source_path:
        audiobook.storage_directory <>
          "/.source-#{Ash.UUIDv7.generate()}/source.mp3"
    }
  end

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
