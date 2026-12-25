defmodule SoundShelfWeb.AudiobookComponents do
  @moduledoc """
  Presentation shared by the library pages.

  Two components report the state of an audiobook, and they are kept apart.

  `saved_state/1` reports what the persisted record says. It is used by the
  library list, which shows the saved records of the library and nothing
  else.

  `live_status/1` reports the execution state of an import compactly. While
  an FFmpeg pass of the executing import decodes, its real live audio
  position joins that compact status. The detail page adds the bounded
  milestone projection of `import_progress/1`: only a stage the backend can
  attribute truthfully, the earlier milestones that stage proves, and the
  absolute time of that record. Neither component claims a percentage or a
  remaining time.
  """

  use Phoenix.Component

  @doc """
  Renders the state an audiobook has saved on the server.

  The label reflects the persisted record only. The note points at the
  audiobook's own page, where the live status, the download and the retry
  are.
  """
  attr :state, :atom, required: true, doc: "the audiobook's saved lifecycle state"

  def saved_state(assigns) do
    ~H"""
    <div class="text-sm text-base-content/70">
      <p class="font-medium">{label(@state)}</p>
      <p>{note(@state)}</p>
    </div>
    """
  end

  @doc """
  Renders the compact live status of an audiobook's import.

  The status is the one the domain read from the record and the job the queue
  owns. Nothing is inferred here, and no percentage and no remaining time is
  claimed. The position is the live audio position of the executing FFmpeg
  pass when there is one: the pass and a number of microseconds, never a raw
  FFmpeg line, a path or a diagnostic.
  """
  attr :status, :atom, required: true, doc: "the execution status of the import"

  attr :progress, :map,
    default: nil,
    doc: "the live FFmpeg position of the executing pass, from the import progress projection"

  def live_status(assigns) do
    ~H"""
    <div class="text-sm text-base-content/70">
      <p class="font-medium">{live_label(@status)}</p>
      <p>{live_note(@status)}</p>
      <p :if={@status == :running and not is_nil(@progress)} id="import-ffmpeg-progress">
        {progress_text(@progress)}
      </p>
    </div>
    """
  end

  @doc """
  Renders the detailed, truthful milestone history of one import.

  A stage is always introduced as the last recorded stage, never as proof of
  what is happening now. Its earlier milestones are the only operations the
  branch must already have completed. The timestamp is stable for the same
  observation and is rendered as absolute UTC.
  """
  attr :progress, :map, required: true, doc: "the private import progress projection"
  attr :acquisition_kind, :atom, required: true, doc: "how the book's source was acquired"

  def import_progress(assigns) do
    assigns =
      assign(assigns, :milestones, milestones(assigns.progress.stage, assigns.acquisition_kind))

    ~H"""
    <div :if={visible?(@progress)} id="import-progress-detail" class="mt-2 space-y-2 text-sm">
      <p :if={stage_text(@progress)} id="import-last-stage" class="break-words text-base-content/70">
        {stage_text(@progress)}
      </p>

      <ul :if={@milestones != []} id="import-milestones" class="space-y-1 text-base-content/70">
        <li :for={milestone <- @milestones}>Done: {milestone}</li>
      </ul>

      <p :if={@progress.timestamp} class="text-base-content/70">
        {time_label(@progress.context)}
        <time id="import-progress-time" datetime={@progress.timestamp}>
          {format_time(@progress.timestamp)}
        </time>
      </p>

      <p
        :if={@progress.context == :last_recorded}
        id="import-stage-note"
        class="text-base-content/70"
      >
        Stages are recorded only at milestones, so the work may already have advanced farther.
        An older record means that no newer milestone was observed, not that the worker has stopped.
      </p>
    </div>
    """
  end

  # The live position line: the operation of the executing pass and the
  # audio position it reached, nothing else. The pass is one of the
  # allowlisted atoms and the position is a number of microseconds, so the
  # line can never carry a raw FFmpeg line, a path or a diagnostic.
  defp progress_text(%{pass: pass, position_us: position_us}) do
    "#{pass_text(pass)} · Audio position #{format_position(position_us)}"
  end

  defp pass_text(:measure_source), do: "Measuring source audio"
  defp pass_text(:measure_verification_source), do: "Measuring source for verification"
  defp pass_text({:calibrate, pass}), do: "Calibrating loudness (pass #{pass})"
  defp pass_text(:encode), do: "Encoding audio"
  defp pass_text(:verify_candidate), do: "Checking prepared audio"
  defp pass_text(:verify_published), do: "Checking published audio"

  # hours:minutes:seconds, zero-padded; the hours are not bounded, because
  # a book can be longer than a day.
  defp format_position(position_us) when is_integer(position_us) do
    seconds = div(position_us, 1_000_000)
    hours = seconds |> div(3600) |> Integer.to_string() |> String.pad_leading(2, "0")
    minutes = seconds |> rem(3600) |> div(60) |> Integer.to_string() |> String.pad_leading(2, "0")
    rest = seconds |> rem(60) |> Integer.to_string() |> String.pad_leading(2, "0")

    "#{hours}:#{minutes}:#{rest}"
  end

  defp label(:processing), do: "Processing"
  defp label(:ready), do: "Ready"
  defp label(:failed), do: "Failed"

  defp note(:processing), do: "Open the audiobook to see whether an import runs."
  defp note(:ready), do: "Open the audiobook for its download."
  defp note(:failed), do: "Open the audiobook for its retry."

  # The compact labels name execution state only. The library list never
  # claims a stage.
  defp live_label(:ready), do: "Ready"
  defp live_label(:failed), do: "Failed"
  defp live_label(:queued), do: "Queued"
  defp live_label(:running), do: "Working"
  defp live_label(:retry_wait), do: "Waiting to retry"
  defp live_label(:not_running), do: "Needs attention"

  # The notes say what the execution state means. No percentage and no
  # remaining time is promised.
  defp live_note(:ready), do: "The audio is prepared and can be downloaded."
  defp live_note(:failed), do: "The import did not finish."
  defp live_note(:queued), do: "The import is waiting for the worker to pick it up."
  defp live_note(:running), do: "The import is running."
  defp live_note(:retry_wait), do: "The import will try again on its own."
  defp live_note(:not_running), do: "No import is running. It needs a person."

  defp visible?(%{stage: stage}) when is_atom(stage) and not is_nil(stage), do: true
  defp visible?(%{timestamp: timestamp}) when is_binary(timestamp), do: true
  defp visible?(_progress), do: false

  defp stage_text(%{stage: nil}), do: nil

  defp stage_text(%{stage: stage, context: :before_retry}) do
    "Last recorded stage before retry: #{stage_label(stage)}"
  end

  defp stage_text(%{stage: stage, context: context})
       when context in [:last_recorded, :no_work_history] do
    "Last recorded stage: #{stage_label(stage)}"
  end

  defp stage_text(_progress), do: nil

  defp stage_label(:acquiring), do: "Acquiring recording"
  defp stage_label(:preparing), do: "Checking and measuring source audio"
  defp stage_label(:encoding), do: "Preparing audio"
  defp stage_label(:checking_candidate), do: "Checking prepared audio"
  defp stage_label(:publishing), do: "Publishing master"
  defp stage_label(:checking_published), do: "Checking published master"
  defp stage_label(:checking_existing), do: "Checking an existing master"

  # A stage is written when the named work begins. The milestones shown for
  # it are therefore only the operations that had to finish before that
  # point. The recovery branch proves nothing about a new acquisition,
  # preparation or publication by this attempt.
  defp milestones(:checking_existing, _kind), do: ["Existing master found"]

  defp milestones(nil, _kind), do: []

  defp milestones(stage, kind) do
    rank = stage_rank(stage)

    [
      if(rank >= 2, do: source_milestone(kind)),
      if(rank >= 3, do: "Source checked and measured"),
      if(rank >= 4, do: "Audio prepared"),
      if(rank >= 5, do: "Prepared audio checked"),
      if(rank >= 6, do: "Master stored")
    ]
    |> Enum.filter(&is_binary/1)
  end

  defp stage_rank(:acquiring), do: 1
  defp stage_rank(:preparing), do: 2
  defp stage_rank(:encoding), do: 3
  defp stage_rank(:checking_candidate), do: 4
  defp stage_rank(:publishing), do: 5
  defp stage_rank(:checking_published), do: 6
  defp stage_rank(_stage), do: 0

  defp source_milestone(:hls), do: "Source available"
  defp source_milestone(_upload), do: "Upload staged"

  defp time_label(:last_recorded), do: "Recorded at"
  defp time_label(:before_retry), do: "Recorded at"
  defp time_label(:no_work_history), do: "Recorded at"
  defp time_label(:started), do: "Import started"
  defp time_label(:queued), do: "Queued"
  defp time_label(:finished), do: "Finished"
  defp time_label(:failed), do: "Failed"
  defp time_label(_context), do: "Recorded at"

  defp format_time(timestamp) do
    case DateTime.from_iso8601(timestamp) do
      {:ok, time, 0} -> Calendar.strftime(time, "%Y-%m-%d %H:%M:%S UTC")
      _invalid -> timestamp
    end
  end
end
