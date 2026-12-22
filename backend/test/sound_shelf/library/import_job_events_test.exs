defmodule SoundShelf.Library.ImportJobEventsTest do
  @moduledoc """
  The import job adapter persists the outcome Oban actually recorded.

  A recorded, retryable failure keeps the audiobook processing and clears its
  activity. The terminal discard moves it to failed. Only fixed, allowlisted
  messages are persisted, and a late event never downgrades a ready audiobook.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog

  alias SoundShelf.Library
  alias SoundShelf.Library.ImportJobEvents
  alias SoundShelf.Library.ImportWorker

  @title "The Long Book"
  @author "A. Writer"

  @missing_source "The staged source is missing or unusable."
  @internal_error "The import failed with an unexpected error."
  @timeout "The import ran out of time."

  test "attaches one handler for the import job events" do
    handlers = :telemetry.list_handlers([:oban, :job, :exception])

    assert Enum.count(handlers, &(&1.id == "sound-shelf-import-job-events")) == 1
  end

  test "projects a stored error onto the fixed safe messages" do
    # a known message survives
    assert ImportJobEvents.safe_message(@timeout) == @timeout
    assert ImportJobEvents.safe_message(@missing_source) == @missing_source

    # a missing error stays missing
    assert ImportJobEvents.safe_message(nil) == nil

    # anything else becomes the fixed internal error, never a raw diagnostic
    assert ImportJobEvents.safe_message("/tmp/book/source.mp3: invalid data") == @internal_error
    assert ImportJobEvents.safe_message("boom") == @internal_error
  end

  test "keeps the audiobook processing while the job waits for its next attempt" do
    audiobook = accept_upload()

    # the worker is running, so the audiobook shows what it is doing
    assert {:ok, _recording} =
             Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

    # the first attempt fails and Oban records the failure
    assert %{failure: 1} = drain()

    job = job(audiobook.id)
    assert job.state == "retryable"
    assert job.attempt == 1

    # the next attempt waits for the ordinary backoff
    assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) == :gt

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.activity == nil
    assert record.last_error == @missing_source

    # the second attempt fails the same way and is recorded the same way
    assert %{failure: 1} = drain()

    job = job(audiobook.id)
    assert job.state == "retryable"
    assert job.attempt == 2

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.activity == nil
    assert record.last_error == @missing_source
  end

  test "fails the audiobook only after the job is discarded" do
    audiobook = accept_upload()

    # the third attempt is the last one the worker asks for
    assert ImportWorker.__opts__()[:max_attempts] == 3

    assert %{failure: 1} = drain()
    assert %{failure: 1} = drain()
    assert Library.get_audiobook!(audiobook.id).state == :processing

    events = capture_job_events(fn -> assert %{discard: 1} = drain() end)

    # the terminal telemetry state is the discard, the recorded job state is
    # the discarded one
    assert Enum.map(events, & &1.state) == [:discard]

    job = job(audiobook.id)

    # the recorded job state is the discarded one, the telemetry state was
    # the discard that the adapter acts on
    assert job.state == "discarded"
    assert job.attempt == 3

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :failed
    assert record.activity == nil
    assert record.last_error == @missing_source
  end

  test "a ready duplicate succeeds without recording a failure" do
    audiobook = accept_upload()

    # the first attempt fails and Oban records the failure
    assert %{failure: 1} = drain()
    assert Library.get_audiobook!(audiobook.id).state == :processing

    # the import reaches its ready state
    assert {:ok, _ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path()})

    # the next attempt is the ready duplicate: the post-ready cleanup cannot
    # resolve the master, so the job stays successful and the audiobook
    # records no audio failure
    events =
      capture_job_events(fn ->
        assert %{success: 1} = drain()
      end)

    assert events == []

    job = job(audiobook.id)
    assert job.state == "completed"

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :ready
    assert record.activity == nil
    assert record.last_error == nil
  end

  test "maps the allowlisted reasons to their fixed messages" do
    audiobook = accept_upload()

    for {reason, message} <- [
          invalid_arguments: "The import job carried invalid arguments.",
          not_owned: "The published master does not belong to this book.",
          decode_failed: "The published master could not be decoded completely.",
          storage_not_configured: "The storage root is not configured."
        ] do
      ImportJobEvents.handle_event(
        [:oban, :job, :exception],
        %{},
        failure_event(audiobook.id, %{result: {:error, reason}}),
        nil
      )

      assert Library.get_audiobook!(audiobook.id).last_error == message
    end
  end

  test "maps the tagged candidate-phase failures to the prepared-audio messages" do
    audiobook = accept_upload()

    for {reason, message} <- [
          decode_failed: "The prepared audio could not be decoded completely.",
          duration_mismatch: "The prepared audio does not match the length of the source.",
          metadata_mismatch: "The prepared audio does not match the book.",
          chapter_mismatch: "The prepared audio lost its chapters.",
          artwork_mismatch: "The prepared audio lost the attached artwork.",
          loudness_out_of_range: "The prepared audio is not loudness normalized.",
          true_peak_too_high: "The prepared audio is too loud."
        ] do
      ImportJobEvents.handle_event(
        [:oban, :job, :exception],
        %{},
        failure_event(audiobook.id, %{result: {:error, {:candidate, reason}}}),
        nil
      )

      assert Library.get_audiobook!(audiobook.id).last_error == message

      # a stored candidate message survives the re-projection when it is read
      assert ImportJobEvents.safe_message(message) == message
    end

    # the untagged atom keeps the published-master wording of the master phase
    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      failure_event(audiobook.id, %{result: {:error, :decode_failed}}),
      nil
    )

    assert Library.get_audiobook!(audiobook.id).last_error ==
             "The published master could not be decoded completely."

    # a tagged atom outside the seven gate atoms becomes the internal error
    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      failure_event(audiobook.id, %{result: {:error, {:candidate, :invalid_media}}}),
      nil
    )

    assert Library.get_audiobook!(audiobook.id).last_error == @internal_error
  end

  test "maps a recorded timeout to a fixed safe error" do
    audiobook = accept_upload()

    # a timeout that Oban recorded as a retryable failure
    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      timeout_event(audiobook.id, :failure),
      nil
    )

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.activity == nil
    assert record.last_error == @timeout

    # the terminal timeout fails the audiobook
    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      timeout_event(audiobook.id, :discard),
      nil
    )

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :failed
    assert record.last_error == @timeout

    # the raw timeout never becomes a diagnostic
    refute record.last_error =~ "timed out"
    refute record.last_error =~ "72000000"
  end

  test "maps an unknown reason to the fixed internal error" do
    audiobook = accept_upload()

    metadata =
      failure_event(audiobook.id, %{
        result: {:error, :secret_reason},
        reason: %Oban.PerformError{reason: {:error, :secret_reason}}
      })

    ImportJobEvents.handle_event([:oban, :job, :exception], %{}, metadata, nil)

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.last_error == @internal_error

    # the unknown reason never becomes a diagnostic
    refute record.last_error =~ "secret_reason"
  end

  test "maps an ordinary exception to a fixed safe error" do
    audiobook = accept_upload()

    metadata =
      failure_event(audiobook.id, %{
        result: nil,
        reason: %RuntimeError{message: "the source /private/tmp/source.mp3 is broken"},
        stacktrace: [{SoundShelf.Storage, :resolve_source, 2, []}]
      })

    ImportJobEvents.handle_event([:oban, :job, :exception], %{}, metadata, nil)

    record = Library.get_audiobook!(audiobook.id)

    # the failure is retryable, so the audiobook stays processing
    assert record.state == :processing
    assert record.activity == nil
    assert record.last_error == @internal_error

    # the raw exception never becomes a diagnostic
    refute record.last_error =~ "RuntimeError"
    refute record.last_error =~ "/private/tmp"
    refute record.last_error =~ "resolve_source"
  end

  test "maps a terminal ordinary exception to the fixed internal error" do
    audiobook = accept_upload()

    # the worker is running, so the audiobook shows what it is doing
    assert {:ok, _recording} =
             Library.record_activity(audiobook, %{}, private_arguments: %{activity: :preparing})

    metadata =
      failure_event(audiobook.id, %{
        state: :discard,
        result: nil,
        reason: %RuntimeError{message: "the source /private/tmp/source.mp3 is broken"},
        stacktrace: [{SoundShelf.Storage, :resolve_source, 2, []}]
      })

    ImportJobEvents.handle_event([:oban, :job, :exception], %{}, metadata, nil)

    record = Library.get_audiobook!(audiobook.id)

    # the terminal failure fails the audiobook and clears its activity
    assert record.state == :failed
    assert record.activity == nil

    # an ordinary exception keeps the fixed internal error message, not the
    # timeout message and never the raw exception
    assert record.last_error == @internal_error
    assert record.last_error != @timeout
    refute record.last_error =~ "RuntimeError"
    refute record.last_error =~ "/private/tmp"
    refute record.last_error =~ "resolve_source"
  end

  test "does not downgrade a ready audiobook with a late event" do
    audiobook = accept_upload()

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path()})

    log =
      capture_log(fn ->
        ImportJobEvents.handle_event(
          [:oban, :job, :exception],
          %{},
          failure_event(ready.id, %{state: :discard}),
          nil
        )

        ImportJobEvents.handle_event(
          [:oban, :job, :exception],
          %{},
          failure_event(ready.id),
          nil
        )
      end)

    record = Library.get_audiobook!(ready.id)
    assert record.state == :ready
    assert record.activity == nil
    assert record.last_error == nil

    # the refused persistence is bounded
    assert log =~ "import_job_mark_failed_refused"
    assert log =~ ready.id
    refute log =~ "/private/tmp"
  end

  test "warns and keeps the recorded outcome when the store fails unexpectedly" do
    audiobook = accept_upload()

    # The store itself fails: the column of the outcome cannot be read.
    Repo.query!("ALTER TABLE audiobooks RENAME COLUMN last_error TO last_error_unreadable")

    log =
      capture_log(fn ->
        ImportJobEvents.handle_event(
          [:oban, :job, :exception],
          %{},
          failure_event(audiobook.id),
          nil
        )
      end)

    # AshPostgres rescues the read failure into an Ash error tuple before
    # the handler sees it, so this is the returned-error refusal path:
    # the fixed event and id reach the log, never the error body — the
    # column name and the server's phrasing stay out either way.
    assert log =~ "import_job_outcome_refused"
    assert log =~ audiobook.id
    refute log =~ "Postgrex"
    refute log =~ "last_error"
    refute log =~ "does not exist"
  end

  test "ignores the events of other workers and queues" do
    audiobook = accept_upload()

    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      failure_event(audiobook.id, %{job: %{worker: "Other.Worker"}}),
      nil
    )

    ImportJobEvents.handle_event(
      [:oban, :job, :exception],
      %{},
      failure_event(audiobook.id, %{job: %{queue: "other"}}),
      nil
    )

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.last_error == nil
  end

  test "warns and keeps the recorded outcome when the persistence is refused" do
    audiobook = accept_upload()

    # A controlled database failure: the attempt error cannot be stored.
    Repo.query!("ALTER TABLE audiobooks ADD CONSTRAINT blocked_error CHECK (last_error IS NULL)")

    on_exit(fn ->
      Repo.query!("ALTER TABLE audiobooks DROP CONSTRAINT IF EXISTS blocked_error")
    end)

    log =
      capture_log(fn ->
        ImportJobEvents.handle_event(
          [:oban, :job, :exception],
          %{},
          failure_event(audiobook.id),
          nil
        )
      end)

    # the refusal is bounded and the audiobook is left where it is
    assert log =~ "import_job_attempt_error_refused"
    assert log =~ audiobook.id
    refute log =~ "last_error"

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.last_error == nil
  end

  test "ignores malformed and untrusted metadata without persisting or logging" do
    audiobook = accept_upload()

    malformed = [
      failure_event(audiobook.id, %{job: %{args: %{"audiobook_id" => "not-a-uuid"}}}),
      failure_event(audiobook.id, %{job: %{args: %{"audiobook_id" => "x\ninjected line"}}}),
      failure_event(audiobook.id, %{job: %{args: %{"audiobook_id" => 42}}}),
      failure_event(audiobook.id, %{job: %{args: %{}}}),
      audiobook.id |> failure_event() |> Map.put(:job, "not a job struct"),
      failure_event(audiobook.id, %{state: :snoozed}),
      %{"job" => "string-keyed"},
      %{},
      nil,
      "garbage"
    ]

    log =
      capture_log(fn ->
        for metadata <- malformed do
          assert :ok =
                   ImportJobEvents.handle_event(
                     [:oban, :job, :exception],
                     %{},
                     metadata,
                     nil
                   )
        end
      end)

    # everything was ignored before it could reach the store or a warning
    refute log =~ "import_job_"

    record = Library.get_audiobook!(audiobook.id)
    assert record.state == :processing
    assert record.last_error == nil
  end

  test "accepts a case-varied generated identity and rejects every other identity" do
    # the generated id itself persists (fresh record: nothing can mask it)
    canonical_audiobook = accept_upload()

    assert :ok =
             ImportJobEvents.handle_event(
               [:oban, :job, :exception],
               %{},
               failure_event(canonical_audiobook.id),
               nil
             )

    assert Library.get_audiobook!(canonical_audiobook.id).last_error == @missing_source

    # the uppercase form of a generated id is normalized and persisted
    uppercase_audiobook = accept_upload()

    assert :ok =
             ImportJobEvents.handle_event(
               [:oban, :job, :exception],
               %{},
               failure_event(String.upcase(uppercase_audiobook.id)),
               nil
             )

    assert Library.get_audiobook!(uppercase_audiobook.id).last_error == @missing_source

    # the hyphenless form is rejected: `Ecto.UUID.dump` requires the
    # canonical 36-character shape, so this id never reaches the store
    hyphenless_audiobook = accept_upload()

    assert :ok =
             ImportJobEvents.handle_event(
               [:oban, :job, :exception],
               %{},
               failure_event(String.replace(hyphenless_audiobook.id, "-", "")),
               nil
             )

    assert Library.get_audiobook!(hyphenless_audiobook.id).last_error == nil

    # a valid uuid of another version is not a generated identity
    other_version_audiobook = accept_upload()

    assert :ok =
             ImportJobEvents.handle_event(
               [:oban, :job, :exception],
               %{},
               failure_event(Ecto.UUID.generate()),
               nil
             )

    assert Library.get_audiobook!(other_version_audiobook.id).last_error == nil
  end

  test "repeated refused persistence stays bounded and the handler stays attached" do
    audiobook = accept_upload()

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path()})

    # three real emissions against a ready record: each is refused by the
    # persisted-state guard, bounded, and the ready outcome is kept
    log =
      capture_log(fn ->
        for _emission <- 1..3 do
          :telemetry.execute(
            [:oban, :job, :exception],
            %{},
            failure_event(ready.id, %{state: :discard})
          )
        end
      end)

    assert [_first, _second, _third] =
             Regex.scan(~r/event=import_job_mark_failed_refused/, log)

    assert log =~ ready.id

    record = Library.get_audiobook!(ready.id)
    assert record.state == :ready
    assert record.last_error == nil

    # the handler survived every refusal and still persists new outcomes
    handlers = :telemetry.list_handlers([:oban, :job, :exception])
    assert Enum.count(handlers, &(&1.id == "sound-shelf-import-job-events")) == 1

    other = accept_upload()

    :telemetry.execute(
      [:oban, :job, :exception],
      %{},
      failure_event(other.id)
    )

    assert Library.get_audiobook!(other.id).last_error == @missing_source
  end

  test "a marker-bearing identity never reaches a warning or the store" do
    audiobook = accept_upload()
    marker = "secret-marker-#{System.unique_integer([:positive])}"

    log =
      capture_log(fn ->
        for id <- [marker, "#{audiobook.id}-#{marker}"] do
          assert :ok =
                   ImportJobEvents.handle_event(
                     [:oban, :job, :exception],
                     %{},
                     failure_event(id),
                     nil
                   )
        end

        # a marker inside the reason/result is bounded to the fixed message
        ImportJobEvents.handle_event(
          [:oban, :job, :exception],
          %{},
          failure_event(audiobook.id, %{
            result: {:error, :invalid_arguments},
            reason: %RuntimeError{message: "broke at #{marker}"},
            stacktrace: [{SoundShelf.Storage, :resolve_source, 2, []}]
          }),
          nil
        )
      end)

    refute log =~ marker

    record = Library.get_audiobook!(audiobook.id)
    refute record.last_error =~ marker
  end

  # -- helpers ------------------------------------------------------------

  # Accepts an upload whose staged reference names no usable source, so the
  # worker fails fast and safely without any media work.
  defp accept_upload do
    directory = "A. Writer/The Long Book #{System.unique_integer([:positive])}"

    reference = %SoundShelf.Storage.Source{
      audiobook_id: Ash.UUIDv7.generate(),
      storage_directory: directory,
      source_path: "#{directory}/source.mp3"
    }

    assert {:ok, audiobook} =
             Library.accept_upload(
               %{title: @title, author: @author},
               private_arguments: %{staged_source: reference}
             )

    audiobook
  end

  # Drains the imports queue, including the attempts that wait for their
  # backoff. The scheduled timestamps are the test's own: no attempt waits.
  defp drain do
    Oban.drain_queue(Oban, queue: :imports, with_scheduled: true)
  end

  # The job of one audiobook.
  defp job(audiobook_id) do
    query = from(job in Oban.Job, where: job.args["audiobook_id"] == ^audiobook_id)

    Repo.one!(query)
  end

  # The relative master path of the accepted book.
  defp master_path do
    "A. Writer/The Long Book #{System.unique_integer([:positive])}/The Long Book.mp3"
  end

  # The metadata of one recorded import job failure, in the shape Oban emits.
  defp failure_event(audiobook_id, overrides \\ %{}) do
    {job_overrides, overrides} = Map.pop(overrides, :job, %{})

    job =
      Map.merge(
        %{
          id: 1,
          worker: "SoundShelf.Library.ImportWorker",
          queue: "imports",
          args: %{"audiobook_id" => audiobook_id},
          attempt: 1,
          max_attempts: 3
        },
        job_overrides
      )

    Map.merge(
      %{
        job: job,
        state: :failure,
        kind: :error,
        result: {:error, :invalid_reference},
        reason: %Oban.PerformError{reason: {:error, :invalid_reference}},
        stacktrace: []
      },
      overrides
    )
  end

  # The metadata of one recorded timeout, in the shape Oban's queue producer
  # emits when a job runs past its deadline.
  defp timeout_event(audiobook_id, state) do
    failure_event(audiobook_id, %{
      state: state,
      result: nil,
      reason: %Oban.TimeoutError{
        reason: :timeout,
        message: "SoundShelf.Library.ImportWorker timed out after 72000000ms"
      }
    })
  end

  # The exception events the given function produces.
  defp capture_job_events(function) do
    parent = self()
    handler_id = "import-job-events-test-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      [:oban, :job, :exception],
      fn _event, _measure, metadata, _config ->
        send(parent, {:job_exception, metadata})
      end,
      nil
    )

    try do
      function.()
    after
      :telemetry.detach(handler_id)
    end

    collect_events([])
  end

  defp collect_events(events) do
    receive do
      {:job_exception, metadata} -> collect_events([metadata | events])
    after
      0 -> Enum.reverse(events)
    end
  end
end
