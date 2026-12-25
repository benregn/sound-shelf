defmodule SoundShelfWeb.AudiobookLive.ChapterComponents do
  @moduledoc "Presentation components for the chapter helper."

  use SoundShelfWeb, :html

  alias SoundShelf.Library

  # The chapters the write would carry for the current draft marks: what
  # the review lists and what the file will carry, one derivation for both.
  defp preview_chapters(marks, codec) do
    positions_ms = Enum.map(marks, & &1.position_ms)
    {:ok, chapters} = Library.chapter_write_plan(positions_ms, codec)
    chapters
  end

  attr :audiobook, :map, required: true
  attr :marks, :list, required: true
  attr :codec, :string, required: true
  attr :master_identity, :map, required: true
  attr :scan_activity, :atom, required: true
  attr :scan_result, :any, required: true
  attr :scan_error, :any, required: true
  attr :write_error, :any, required: true
  attr :write_notice, :any, required: true

  def draft_helper(assigns) do
    ~H"""
    <div id="chapter-helper" class="mt-4">
      <div class="lg:grid lg:grid-cols-[minmax(16rem,20rem)_minmax(0,1fr)] lg:items-start lg:gap-6">
        <aside
          id="chapter-player-panel"
          aria-labelledby="chapter-player-heading"
          tabindex="-1"
          class="rounded-box border border-base-300 bg-base-100 p-3 lg:sticky lg:top-4 lg:self-start"
        >
          <h2 id="chapter-player-heading" class="text-base font-medium break-words">
            {@audiobook.title}
          </h2>
          <p :if={@master_identity} class="mt-1 text-sm text-base-content/70">
            Length {format_position_ms(@master_identity.duration_ms)}
          </p>

          <div id="chapter-player" phx-update="ignore" class="mt-2">
            <audio
              id="chapter-audio"
              controls
              preload="metadata"
              src={~p"/audiobooks/#{@audiobook.id}/preview"}
              class="w-full"
            ></audio>
            <p
              id="chapter-player-status"
              data-player-status
              role="status"
              class="mt-2 text-sm text-base-content/70"
            >
              Choose Preview to hear a chapter boundary.
            </p>
          </div>

          <div class="mt-2 flex flex-wrap items-center gap-2">
            <button
              id="mark-start-button"
              type="button"
              data-mark-start
              class="btn btn-primary"
            >
              Mark start here
            </button>
          </div>

          <nav aria-label="Chapter sections" class="mt-3 text-sm">
            <ul class="flex flex-wrap gap-x-3 gap-y-1 lg:block lg:space-y-1">
              <li><.link href="#chapter-scan-section" class="link">Quiet-gap suggestions</.link></li>
              <li><.link href="#chapter-marks-section" class="link">Marked starts</.link></li>
              <li :if={@marks != []}>
                <.link href="#chapter-save-section" class="link">Review and save</.link>
              </li>
            </ul>
          </nav>
        </aside>

        <div class="mt-6 min-w-0 space-y-6 lg:mt-0">
          <p
            id="chapter-write-status"
            role="status"
            class={["text-sm text-base-content/70", is_nil(@write_notice) && "sr-only"]}
          >
            {@write_notice || "Chapter mark status"}
          </p>

          <p
            :if={@write_error}
            id="chapter-write-error"
            role="alert"
            class="text-sm text-error"
          >
            {@write_error}
          </p>

          <.scan_section
            scan_activity={@scan_activity}
            scan_result={@scan_result}
            scan_error={@scan_error}
            marks={@marks}
          />
          <.marks_section marks={@marks} duration_ms={@master_identity.duration_ms} />

          <section :if={@marks != []} id="chapter-save-section" tabindex="-1" class="scroll-mt-4">
            <.draft_review
              marks={@marks}
              duration_seconds={@master_identity.duration_seconds}
              codec={@codec}
            />
            <p class="mt-3 lg:hidden">
              <.link href="#chapter-player-panel" class="link text-sm">Back to player</.link>
            </p>
          </section>
        </div>
      </div>
    </div>
    """
  end

  attr :scan_activity, :atom, required: true
  attr :scan_result, :any, required: true
  attr :scan_error, :any, required: true
  attr :marks, :list, required: true

  defp scan_section(assigns) do
    ~H"""
    <section
      id="chapter-scan-section"
      aria-labelledby="chapter-scan-heading"
      tabindex="-1"
      class="scroll-mt-4"
    >
      <h2 id="chapter-scan-heading" class="text-lg font-medium">Quiet gap suggestions</h2>
      <p class="text-sm text-base-content/70">
        Scanning is a bounded pass over the audio, so a long book can take a while and may time out. Manual marking remains available.
      </p>

      <p id="chapter-scan-status" role="status" class="mt-2 text-sm text-base-content/70">
        {scan_status_message(@scan_activity, @scan_result, @scan_error)}
      </p>

      <div class="mt-2 flex flex-wrap items-center gap-2">
        <button
          id="scan-gaps-button"
          type="button"
          phx-click="scan_gaps"
          data-scan-button
          disabled={@scan_activity == :running}
          class="btn btn-sm"
        >
          {scan_button_label(@scan_activity, @scan_result)}
        </button>
        <span
          :if={@scan_activity == :running}
          id="chapter-scan-scanning"
          class="inline-flex items-center gap-2 text-sm text-base-content/70"
        >
          <span class="loading loading-spinner loading-xs" aria-hidden="true"></span>
          Scanning the audio for quiet gaps…
        </span>
        <span
          :if={@scan_activity == :running}
          id="chapter-scan-elapsed"
          data-scan-elapsed
          class="text-sm text-base-content/70"
        >
          0 s elapsed
        </span>
      </div>

      <p
        :if={scan_failed?(@scan_activity)}
        id="chapter-scan-failed"
        role="alert"
        class="mt-2 text-sm text-error"
      >
        {scan_error_message(@scan_error)}
      </p>

      <div :if={@scan_result}>
        <p
          :if={@scan_activity in [:running, :failed]}
          id="chapter-scan-previous"
          class="mt-2 text-sm text-base-content/70"
        >
          Showing the previous scan.
        </p>

        <p :if={scan_truncated?(@scan_result)} id="chapter-scan-truncated" class="mt-2 text-sm">
          Showing {length(@scan_result.positions_ms)} of {@scan_result.total} quiet-gap suggestions.
        </p>

        <p
          :if={@scan_result.positions_ms == []}
          id="chapter-scan-empty"
          class="mt-2 text-sm"
        >
          No quiet gaps found.
        </p>

        <ol id="chapter-suggestions" class="mt-2 space-y-2">
          <li
            :for={row <- suggestion_rows(@scan_result, @marks)}
            id={"suggestion-#{row.position_ms}"}
            class="rounded-box border border-base-300 px-3 py-2"
          >
            <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
              <div class="min-w-0 flex-1">
                <span class="block text-sm font-medium">
                  {suggestion_title(row)}
                </span>
                <span :if={row.distance_ms} class="block text-sm text-base-content/70">
                  {format_duration_ms(row.distance_ms)} after the previous candidate
                </span>
                <span :if={row.marked_number} class="block text-sm text-success">
                  Marked · Chapter {row.marked_number}
                </span>
              </div>
              <button
                type="button"
                data-preview-ms={row.position_ms}
                aria-label={"Preview suggested chapter start at #{format_position_ms(row.position_ms)}"}
                class="btn btn-sm"
              >
                Preview
              </button>
              <button
                :if={row.marked_number}
                type="button"
                aria-disabled="true"
                aria-label={"Chapter start at #{format_position_ms(row.position_ms)} is already marked"}
                class="btn btn-sm btn-disabled"
              >
                Mark
              </button>
              <button
                :if={!row.marked_number}
                type="button"
                phx-click="mark_start"
                phx-value-position_ms={row.position_ms}
                aria-label={"Mark suggested chapter start at #{format_position_ms(row.position_ms)}"}
                class="btn btn-sm"
              >
                Mark
              </button>
            </div>
          </li>
        </ol>
      </div>

      <p class="mt-3 lg:hidden">
        <.link href="#chapter-player-panel" class="link text-sm">Back to player</.link>
      </p>
    </section>
    """
  end

  attr :marks, :list, required: true
  attr :duration_ms, :integer, required: true

  defp marks_section(assigns) do
    ~H"""
    <section
      id="chapter-marks-section"
      aria-labelledby="chapter-marks-heading"
      tabindex="-1"
      class="scroll-mt-4"
    >
      <h2 id="chapter-marks-heading" class="text-lg font-medium">Marked starts</h2>
      <p :if={@marks == []} id="chapter-marks-empty" class="text-sm text-base-content/70">
        No chapter starts marked yet.
      </p>
      <ol :if={@marks != []} id="chapter-marks" class="space-y-2">
        <li
          :for={row <- mark_rows(@marks, @duration_ms)}
          id={"mark-#{row.mark.id}"}
          class="rounded-box border border-base-300 px-3 py-2"
        >
          <div class="flex flex-wrap items-center gap-x-3 gap-y-2">
            <div class="min-w-0 flex-1">
              <span class="block font-medium">Chapter {row.number}</span>
              <span class="block text-sm text-base-content/70">
                Starts at {format_position_ms(row.mark.position_ms)}
              </span>
              <span :if={row.spacing_ms} class="block text-sm text-base-content/70">
                Draft spacing: {format_duration_ms(row.spacing_ms)} {row.spacing_label}
              </span>
            </div>
            <button
              type="button"
              data-preview-ms={row.mark.position_ms}
              aria-label={"Preview Chapter #{row.number} at #{format_position_ms(row.mark.position_ms)}"}
              class="btn btn-sm"
            >
              Preview
            </button>
            <button
              type="button"
              phx-click="unmark"
              phx-value-id={row.mark.id}
              data-unmark
              aria-label={"Unmark Chapter #{row.number} at #{format_position_ms(row.mark.position_ms)}"}
              class="btn btn-sm"
            >
              Unmark
            </button>
          </div>
        </li>
      </ol>
      <p class="mt-3 lg:hidden">
        <.link href="#chapter-player-panel" class="link text-sm">Back to player</.link>
      </p>
    </section>
    """
  end

  attr :marks, :list, required: true
  attr :duration_seconds, :any, required: true
  attr :codec, :string, required: true

  @doc """
  Renders the writable draft review for explicit positions, duration and codec.

  The component is a pure presentation boundary: it applies the writer's
  exclusive rounded-duration limit to the raw stored positions before it
  offers Save, without changing either the mark validation or the library's
  own write validation.
  """
  def draft_review(assigns) do
    assigns =
      assign(
        assigns,
        :review,
        draft_review_data(assigns.marks, assigns.codec, assigns.duration_seconds)
      )

    ~H"""
    <div>
      <h2 class="text-lg font-medium">Review and save chapters</h2>
      <p class="text-sm text-base-content/70">
        Saving replaces the library file in place without re-encoding its audio. The original file is retained privately for at least 30 days, and restoring it makes the saved marks editable again. Restore consumes that backup.
      </p>
      <p class="mt-1 text-sm text-base-content/70">
        One mark can be enough when it is inside the writable part of the file.
      </p>

      <div
        :if={@review.invalid_positions != []}
        id="save-review-invalid"
        role="alert"
        class="mt-3 text-sm text-error"
      >
        <p>{invalid_positions_message(@review.invalid_positions)}</p>
      </div>

      <div :if={@review.invalid_positions == []}>
        <p
          :if={@review.mp3_late_first}
          id="mp3-late-first-note"
          class="mt-2 text-sm text-base-content/70"
        >
          Audio before {format_position_ms(@review.first_mark_ms)} remains playable; it is simply before the first embedded chapter.
        </p>
        <p
          :if={@review.aac_late_first}
          id="aac-late-first-note"
          class="mt-2 text-sm text-base-content/70"
        >
          The first marked start is {format_position_ms(@review.first_mark_ms)}, but AAC/M4A chapter 1 starts at 0:00. Mark 0:00 as well if you want the later boundary kept explicitly; SoundShelf does not insert that chapter for you.
        </p>

        <ol id="save-preview" class="mt-2 space-y-1">
          <li
            :for={row <- @review.rows}
            id={"save-preview-#{row.number}"}
            class="flex flex-wrap items-center gap-x-3 gap-y-1"
          >
            <span class="font-medium">{row.title}</span>
            <span class="text-sm text-base-content/70">
              starts at {format_position_ms(row.start_ms)} → {format_position_ms(row.end_ms)}
            </span>
            <span class="text-sm text-base-content/70">{format_duration_ms(row.duration_ms)}</span>
          </li>
        </ol>
        <div class="mt-3">
          <button
            id="save-chapters-button"
            type="button"
            phx-click="save_chapters"
            data-focus-on-remove
            class="btn btn-primary"
          >
            Save chapters to file
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :file_chapters, :list, required: true
  attr :restore_state, :atom, required: true
  attr :write_error, :any, required: true

  def saved_chapters(assigns) do
    ~H"""
    <div id="chapters-saved" class="mt-4 text-sm">
      <p class="font-medium">The chapters are saved in the audio file.</p>
      <p class="text-base-content/70">
        The marked starts are read-only while these chapters are in the file.
      </p>

      <div :if={@restore_state == :available} id="chapter-restore-available" class="mt-2">
        <p class="text-base-content/70">
          The original file is kept as a backup for at least 30 days after saving. Restoring replaces the chaptered file, consumes that backup, and makes the saved marks editable again.
        </p>
        <button
          id="restore-original-button"
          type="button"
          phx-click="restore_original"
          data-focus-on-remove
          data-confirm="Restore the original file? This replaces the chaptered file and consumes the backup. The saved chapter marks stay stored and become editable again."
          class="btn btn-sm mt-2"
        >
          Restore original file
        </button>
      </div>

      <p
        :if={@restore_state == :gone}
        id="chapter-restore-gone"
        class="mt-2 text-base-content/70"
      >
        No original backup is available for this audiobook, so these chapters cannot be changed here.
      </p>

      <p
        :if={@restore_state == :unavailable}
        id="chapter-restore-unavailable"
        class="mt-2 text-base-content/70"
      >
        Restoring the original file is not available right now.
      </p>

      <p
        :if={@write_error}
        id="chapter-restore-error"
        role="alert"
        class="mt-2 text-sm text-error"
      >
        {@write_error}
      </p>

      <.actual_chapter_list id="file-chapters" chapters={@file_chapters} />
    </div>
    """
  end

  attr :file_chapters, :list, required: true
  attr :file_has_chapters, :boolean, required: true
  attr :write_error, :any, required: true

  def restoring_chapters(assigns) do
    ~H"""
    <div id="chapters-restoring" class="mt-4 text-sm">
      <p class="font-medium">Restoring the original audio file…</p>
      <p class="text-base-content/70">
        The marked starts are frozen while the restore runs. Work continues if you leave this page.
      </p>

      <p
        :if={@write_error}
        id="chapter-operation-error"
        role="alert"
        class="mt-2 text-sm text-error"
      >
        {@write_error}
      </p>

      <div :if={@file_has_chapters and @file_chapters != []}>
        <p class="mt-2 text-base-content/70">The file currently still has these embedded chapters:</p>
        <.actual_chapter_list id="restoring-file-chapters" chapters={@file_chapters} />
      </div>

      <p
        :if={@file_has_chapters and @file_chapters == []}
        id="restoring-file-chapters-unreadable"
        class="mt-2 text-base-content/70"
      >
        The current file still has embedded chapters, but their details could not be read. Editing stays frozen until the active restore settles.
      </p>

      <p
        :if={not @file_has_chapters}
        id="restoring-file-chapterless"
        class="mt-2 text-base-content/70"
      >
        The current file has no embedded chapters. Editing stays frozen until the active restore settles.
      </p>
    </div>
    """
  end

  attr :marks, :list, required: true
  attr :codec, :string, required: true
  attr :duration_seconds, :any, required: true
  attr :write_error, :any, required: true

  def saving_chapters(assigns) do
    assigns =
      assign(
        assigns,
        :rows,
        planned_review_rows(assigns.marks, assigns.codec, assigns.duration_seconds)
      )

    ~H"""
    <div id="chapters-saving" class="mt-4 text-sm">
      <p class="font-medium">Saving the chapters into the audio file…</p>
      <p class="text-base-content/70">
        The marked starts are frozen while the write runs. Work continues if you leave this page.
      </p>

      <p
        :if={@write_error}
        id="chapter-operation-error"
        role="alert"
        class="mt-2 text-sm text-error"
      >
        {@write_error}
      </p>

      <p class="mt-2 text-base-content/70">The planned chapter ranges being written are:</p>
      <ol id="saving-marks" class="mt-2 space-y-1">
        <li
          :for={row <- @rows}
          id={"saving-mark-#{row.number}"}
          class="flex flex-wrap items-center gap-x-3 gap-y-1"
        >
          <span class="font-medium">{row.title}</span>
          <span class="text-sm text-base-content/70">
            {format_position_ms(row.start_ms)} → {format_position_ms(row.end_ms)}
          </span>
          <span class="text-sm text-base-content/70">{format_duration_ms(row.duration_ms)}</span>
        </li>
      </ol>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :chapters, :list, required: true

  defp actual_chapter_list(assigns) do
    ~H"""
    <ol id={@id} class="mt-2 space-y-1">
      <li
        :for={chapter <- @chapters}
        id={"#{@id}-#{chapter.number}"}
        class="flex flex-wrap items-center gap-x-3 gap-y-1"
      >
        <span class="font-medium">{chapter.title}</span>
        <span :if={chapter.end} class="text-sm text-base-content/70">
          {format_position_ms(round(chapter.start * 1000))} → {format_position_ms(
            round(chapter.end * 1000)
          )}
        </span>
        <span :if={!chapter.end} class="text-sm text-base-content/70">
          {format_position_ms(round(chapter.start * 1000))}
        </span>
        <span :if={chapter.end} class="text-sm text-base-content/70">
          {format_duration_ms(round((chapter.end - chapter.start) * 1000))}
        </span>
      </li>
    </ol>
    """
  end

  # One shared candidate row shape covers the explicit book start and every
  # quiet-gap suggestion. Distances are computed against the preceding
  # candidate, with zero as the first predecessor; exact millisecond matches
  # are marked through the lookup built once for the whole list.
  defp suggestion_rows(scan_result, marks) do
    chapter_numbers = chapter_numbers(marks)
    positions = [0 | scan_result.positions_ms]

    {rows, _last} =
      Enum.map_reduce(positions, 0, fn position_ms, previous_ms ->
        row = %{
          position_ms: position_ms,
          distance_ms: if(position_ms == 0, do: nil, else: position_ms - previous_ms),
          marked_number: Map.get(chapter_numbers, position_ms)
        }

        {row, position_ms}
      end)

    rows
  end

  defp suggestion_title(%{position_ms: 0}), do: "0:00 — the start of the book"
  defp suggestion_title(row), do: format_position_ms(row.position_ms)

  defp chapter_numbers(marks) do
    marks
    |> Enum.with_index(1)
    |> Map.new(fn {mark, number} -> {mark.position_ms, number} end)
  end

  # Ordered marks are zipped with their ordered successors in one pass. The
  # final spacing ends at the probed end of the book; it is draft spacing,
  # not a chapter duration the file already carries.
  defp mark_rows(marks, duration_ms) do
    numbered = Enum.with_index(marks, 1)
    following = marks |> Enum.drop(1) |> Enum.map(& &1.position_ms)
    ends = following ++ [duration_ms]

    numbered
    |> Enum.zip(ends)
    |> Enum.map(fn {{mark, number}, end_ms} ->
      spacing_ms = end_ms && end_ms - mark.position_ms

      %{
        mark: mark,
        number: number,
        spacing_ms: spacing_ms,
        spacing_label: if(number == length(marks), do: "to the end of the book", else: "to the next start")
      }
    end)
  end

  defp draft_review_data(marks, codec, duration_seconds) do
    write_limit_ms = round(duration_seconds * 1000)

    invalid_positions =
      marks
      |> Enum.map(& &1.position_ms)
      |> Enum.filter(&(&1 >= write_limit_ms))

    rows =
      if invalid_positions == [] do
        planned_review_rows(marks, codec, duration_seconds)
      else
        []
      end

    first_mark_ms = marks |> List.first() |> then(& &1.position_ms)
    first_planned_ms = rows |> List.first() |> then(fn row -> if row, do: row.start_ms end)
    late_first = first_mark_ms > 0

    %{
      invalid_positions: invalid_positions,
      rows: rows,
      first_mark_ms: first_mark_ms,
      mp3_late_first: codec == "mp3" and late_first and first_planned_ms == first_mark_ms,
      aac_late_first: codec == "aac" and late_first and first_planned_ms == 0
    }
  end

  defp planned_review_rows(_marks, _codec, nil), do: []

  defp planned_review_rows(marks, codec, duration_seconds) do
    chapters = preview_chapters(marks, codec)
    write_limit_ms = round(duration_seconds * 1000)
    starts_ms = Enum.map(chapters, &round(&1.start * 1000))
    ends_ms = Enum.drop(starts_ms, 1) ++ [write_limit_ms]

    chapters
    |> Enum.with_index(1)
    |> Enum.zip(starts_ms)
    |> Enum.zip(ends_ms)
    |> Enum.map(fn {{{chapter, number}, start_ms}, end_ms} ->
      %{
        number: number,
        title: chapter.title,
        start_ms: start_ms,
        end_ms: end_ms,
        duration_ms: end_ms - start_ms
      }
    end)
  end

  defp invalid_positions_message([position_ms]) do
    "Remove the start at #{format_position_ms(position_ms)} or mark a slightly earlier position before saving."
  end

  defp invalid_positions_message(positions_ms) do
    times = Enum.map_join(positions_ms, ", ", &format_position_ms/1)
    "Remove the starts at #{times} or mark slightly earlier positions before saving."
  end

  defp scan_button_label(:running, _scan_result), do: "Scanning…"
  defp scan_button_label(_activity, %{}), do: "Scan again"
  defp scan_button_label(:failed, _scan_result), do: "Scan again"
  defp scan_button_label(_activity, _scan_result), do: "Scan for quiet gaps"

  defp scan_failed?(:failed), do: true
  defp scan_failed?(_scan), do: false

  defp scan_truncated?(%{truncated: truncated}), do: truncated
  defp scan_truncated?(_scan), do: false

  defp scan_status_message(:running, scan_result, _error) do
    previous = if scan_result, do: " The previous scan remains visible.", else: ""
    "Scanning audio for quiet gaps. Manual marking still works." <> previous
  end

  defp scan_status_message(:failed, %{}, _error) do
    "The latest scan failed; showing the previous scan."
  end

  defp scan_status_message(:failed, _scan_result, error) do
    scan_error_message(error)
  end

  defp scan_status_message(_activity, %{source: :reopened} = scan, _error) do
    "Reopened the last completed scan: " <> scan_result_count(scan)
  end

  defp scan_status_message(_activity, %{} = scan, _error) do
    "Scan complete: " <> scan_result_count(scan)
  end

  defp scan_status_message(_activity, _scan, _error) do
    "No quiet-gap scan has run yet. Manual marking always works."
  end

  defp scan_result_count(%{positions_ms: []}), do: "no quiet gaps found."

  defp scan_result_count(%{truncated: true} = scan) do
    "showing #{length(scan.positions_ms)} of #{scan.total} quiet-gap suggestions."
  end

  defp scan_result_count(scan) do
    count = length(scan.positions_ms)
    noun = if count == 1, do: "quiet-gap suggestion", else: "quiet-gap suggestions"
    "#{count} #{noun}."
  end

  defp scan_error_message(:timeout) do
    "The scan could not be completed within its time limit. Try scanning again, or mark chapter starts manually."
  end

  defp scan_error_message(:unavailable) do
    "The scan could not be completed because the audio file is unavailable right now. Try again later, or mark chapter starts manually."
  end

  defp scan_error_message(:audio_changed) do
    "The audio changed while scanning, so this scan was discarded. Start a new scan for the current file."
  end

  defp scan_error_message(_reason) do
    "The scan could not be completed. Try scanning again, or mark chapter starts manually."
  end

  # Exact millisecond positions keep neighboring marks distinct. Long times
  # keep an hour field; whole seconds stay compact, while fractional starts
  # and short differences carry their milliseconds.
  def format_position_ms(position_ms) do
    seconds = div(position_ms, 1000)
    milliseconds = rem(position_ms, 1000)
    hours = div(seconds, 3600)
    minutes = seconds |> div(60) |> rem(60)
    rest = rem(seconds, 60)

    base =
      if hours > 0 do
        "#{hours}:#{pad(minutes)}:#{pad(rest)}"
      else
        "#{minutes}:#{pad(rest)}"
      end

    if milliseconds == 0 do
      base
    else
      milliseconds_text = milliseconds |> Integer.to_string() |> String.pad_leading(3, "0")
      base <> "." <> milliseconds_text
    end
  end

  defp format_duration_ms(duration_ms) when duration_ms < 1_000, do: "#{duration_ms} ms"

  defp format_duration_ms(duration_ms) when duration_ms < 60_000 do
    if rem(duration_ms, 1000) == 0 do
      "#{div(duration_ms, 1000)} s"
    else
      format_position_ms(duration_ms)
    end
  end

  defp format_duration_ms(duration_ms), do: format_position_ms(duration_ms)

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
