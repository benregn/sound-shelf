defmodule SoundShelf.Library.ImportJobEvents do
  @moduledoc """
  Persists the outcome Oban actually recorded for an import job.

  Oban records a failed attempt in the database and then emits the
  `[:oban, :job, :exception]` event. This module is the only listener of
  that event, and it is attached once, when the application starts. The
  handler is synchronous: it runs in the process that recorded the outcome,
  right after the outcome was recorded.

  Only the import worker on the `imports` queue is handled. Every other
  worker, every other queue and every other event is ignored.

  The telemetry state decides what happens.

  - `:failure` is a recorded, retryable failure. The audiobook stays
    processing: the processing-only `record_attempt_error` action stores
    the bounded error and clears the activity.
  - `:discard` is the terminal outcome. The recorded job state is the
    `discarded` string, but the telemetry state is the `:discard` atom, and
    the guarded `mark_failed` action moves the audiobook to failed.

  Only fixed, allowlisted messages are persisted. A raw exception, a
  stacktrace, a command output, a path, a job argument and every other piece
  of metadata never becomes a diagnostic. A reason that is not allowlisted
  becomes the fixed internal error message, and a recorded timeout becomes
  the fixed timeout message.

  The stored message is projected again when it is read for a caller: only a
  message of this allowlist survives, so a raw diagnostic that a caller
  stored on the record is never handed out.

  A refused persistence logs a bounded warning and leaves the audiobook
  where it is. That is the documented operator-attention case: an audiobook
  that stays processing needs a person, not a repair loop. There is no
  scan, no timer and no extra process.

  A late event cannot downgrade a ready audiobook. Both actions are guarded
  by the persisted state, so a failure that arrives after the ready commit
  is refused and reported.
  """

  alias SoundShelf.AshError
  alias SoundShelf.Library
  alias SoundShelf.ObanJobSettlement

  require Logger

  @handler_id "sound-shelf-import-job-events"
  @event [:oban, :job, :exception]
  @worker "SoundShelf.Library.ImportWorker"
  @queue "imports"

  # The allowlisted reasons of the import path and their fixed messages.
  # Every other reason becomes the fixed internal error message.
  @timeout_message "The import ran out of time."

  @safe_messages %{
    invalid_arguments: "The import job carried invalid arguments.",
    unknown_audiobook: "The import record could not be read.",
    unknown_state: "The import record is in an unknown state.",
    ready_failed: "The import could not store its verified master.",
    invalid_reference: "The staged source is missing or unusable.",
    invalid_media: "The source file could not be read as audio.",
    unsupported_format: "The source format is not supported.",
    unsupported_channels: "The source channel layout is not supported.",
    unsupported_sample_rate: "The source sample rate is not supported.",
    acquisition_failed: "The recording could not be acquired.",
    acquisition_unsupported: "The recording is not supported.",
    unmeasurable_audio: "The source audio could not be measured.",
    invalid_metadata: "The book metadata could not be used.",
    decode_failed: "The published master could not be decoded completely.",
    duration_mismatch: "The published master does not match the length of the source.",
    metadata_mismatch: "The published master does not match the book.",
    artwork_mismatch: "The published master lost the attached artwork.",
    chapter_mismatch: "The published master lost its chapters.",
    loudness_out_of_range: "The published master is not loudness normalized.",
    true_peak_too_high: "The published master is too loud.",
    not_owned: "The published master does not belong to this book.",
    unsafe_file: "The published master is not an owned file.",
    storage_not_configured: "The storage root is not configured.",
    unsafe_storage_root: "The storage root is not a safe private directory.",
    timeout: @timeout_message
  }

  # The candidate-phase messages of the seven shared gate atoms. A
  # preparation failure is tagged `{:candidate, atom}` by the worker, so the
  # same atom projects to the prepared-audio wording of the candidate phase;
  # the untagged atom keeps the published-master wording of the master
  # phase.
  @candidate_messages %{
    decode_failed: "The prepared audio could not be decoded completely.",
    duration_mismatch: "The prepared audio does not match the length of the source.",
    metadata_mismatch: "The prepared audio does not match the book.",
    chapter_mismatch: "The prepared audio lost its chapters.",
    artwork_mismatch: "The prepared audio lost the attached artwork.",
    loudness_out_of_range: "The prepared audio is not loudness normalized.",
    true_peak_too_high: "The prepared audio is too loud."
  }

  @internal_message "The import failed with an unexpected error."

  # The fixed messages of the allowlist, as they are stored on a record.
  @safe_message_texts Map.values(@safe_messages) ++ Map.values(@candidate_messages)

  @doc """
  Attaches the one handler that persists the import job outcomes.

  The handler is attached before the queue starts, so the first recorded
  failure already has its persisted outcome. Attaching it twice is not an
  error.
  """
  @spec attach() :: :ok
  def attach do
    case :telemetry.attach(@handler_id, @event, &__MODULE__.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  @doc """
  Handles one recorded import job failure.

  The projector is total: an accepted outcome is persisted with a bounded
  message for a canonical generated identity, and every other input is
  ignored — another worker, another queue, another telemetry state, a
  malformed job shape and any identity that is not a generated UUIDv7. A
  recorded retryable failure stores the bounded error of the attempt and
  keeps the audiobook processing. A terminal discard fails the audiobook
  through the guarded action. A refused persistence is reported inside the
  persistence boundary itself, so the job keeps the outcome Oban recorded.
  """
  @spec handle_event(list(), map(), map(), term()) :: :ok
  def handle_event(@event, _measure, metadata, _config) do
    case project(metadata) do
      {:persist, audiobook_id, message, action, event} ->
        persist(audiobook_id, message, action, event)

      :ignore ->
        :ok
    end

    :ok
  end

  # The projector is total. It accepts only an import outcome with a valid
  # generated identity and yields exactly one fixed action/message choice;
  # every other input is ignored. The untrusted argument identity is
  # canonicalized here, so a crafted binary can never reach a log or the
  # store as a raw value.
  defp project(metadata) do
    with {:ok, audiobook_id} <- identity(metadata),
         {:ok, action, event} <- outcome(metadata) do
      {:persist, audiobook_id, message(metadata), action, event}
    else
      :error -> :ignore
    end
  end

  # The audiobook of the recorded job. Only the import worker on the imports
  # queue is handled, and only a generated UUIDv7 identity is accepted —
  # canonicalized, so the value that reaches the store or a bounded warning
  # is always the canonical form.
  defp identity(%{
         job: %{args: %{"audiobook_id" => id}, worker: @worker, queue: @queue}
       })
       when is_binary(id) do
    ObanJobSettlement.canonical_uuid_v7(id)
  end

  defp identity(_metadata), do: :error

  # The telemetry state decides the outcome. A recorded retryable failure
  # keeps the audiobook processing, the terminal discard fails it. Every
  # other state is ignored.
  defp outcome(%{state: :failure}), do: {:ok, &attempt_error/2, "attempt_error"}
  defp outcome(%{state: :discard}), do: {:ok, &failure/2, "mark_failed"}
  defp outcome(_metadata), do: :error

  # The bounded error of the attempt. The processing-only action clears the
  # activity and keeps the audiobook processing.
  defp attempt_error(record, message) do
    Library.record_attempt_error(record, %{}, private_arguments: %{last_error: message})
  end

  # The bounded error of the exhausted job. The guarded action moves the
  # audiobook to failed.
  defp failure(record, message) do
    Library.mark_failed(record, %{}, private_arguments: %{last_error: message})
  end

  @doc """
  Projects a stored error onto the fixed, allowlisted messages.

  The stored error of an audiobook is a message. Only a message of the
  allowlist survives. Anything else, for example a raw diagnostic or a path
  that a caller stored, becomes the fixed internal error message. A missing
  error stays missing.
  """
  @spec safe_message(String.t() | nil) :: String.t() | nil
  def safe_message(nil), do: nil

  def safe_message(message) when is_binary(message) do
    if message in @safe_message_texts do
      message
    else
      @internal_message
    end
  end

  # The recorded outcome is stored on the audiobook itself. A refused
  # persistence is reported and leaves the audiobook where it is. Ash
  # re-raises any raised failure of the read or the update as
  # `Ash.Error.Unknown`, so no narrower failure class is reachable here:
  # a raise is a bug or an infrastructure failure surfacing as itself.
  # Telemetry logs it and detaches this handler, and reattachment
  # requires an application restart — an operational consequence, not
  # data loss, so the failure is allowed to surface instead of being
  # laundered into a store refusal.
  defp persist(audiobook_id, message, action, event) do
    case Library.get_audiobook(audiobook_id) do
      {:ok, record} ->
        case action.(record, message) do
          {:ok, _record} -> :ok
          {:error, _error} -> refused(event, record.id)
        end

      {:error, error} ->
        if AshError.not_found?(error), do: :ok, else: refused("outcome", audiobook_id)
    end
  end

  # Only a fixed, allowlisted message is stored. A tagged candidate-phase
  # failure of the preparation projects to the prepared-audio wording, a
  # recorded timeout has its own message, an unknown reason becomes the
  # internal error message.
  defp message(metadata) do
    case metadata do
      %{result: {:error, {:candidate, reason}}} when is_atom(reason) ->
        Map.get(@candidate_messages, reason, @internal_message)

      %{result: {:error, reason}} when is_atom(reason) ->
        Map.get(@safe_messages, reason, @internal_message)

      %{reason: %Oban.TimeoutError{}} ->
        @timeout_message

      _other ->
        @internal_message
    end
  end

  # The refusal is bounded: the event and the audiobook. No raw error, no
  # path and no exception ever reach the log.
  defp refused(event, id) do
    Logger.warning("import_job_#{event}_refused event=import_job_#{event}_refused id=#{id}")
  end
end
