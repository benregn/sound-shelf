defmodule SoundShelfWeb.AudiobookLive.Chapters do
  @moduledoc """
  The chapter helper of one audiobook: mark chapter starts by ear.

  The helper is for a ready audiobook whose master has no embedded chapters.
  It plays the owned master inline in one player, marks the playback position
  as a draft chapter start on request, lists the saved starts numbered in
  playback order and unmarks them one at a time.

  Every change is stored before the page acknowledges it: the numbered list
  is always read back from the library after a write, so a reload or a
  restart restores exactly the saved marks. A write that fails is shown as
  failed; it is never reported as saved. The numbers are derived from the
  sorted positions when the list renders; no number is stored.

  The playback position lives in the browser, so the manual mark is pushed
  by the page's own player hook with the current time of the one audio
  element. The server validates the position against the master itself —
  the owned ready book, its chapterless master and its probed duration —
  through the library action; no position, duration or path of the request
  is ever trusted.

  On request the helper scans the audio for quiet gaps in a background task
  of the page and offers the end of each gap — and always the start of the
  book — as a candidate chapter start. Each candidate is previewable from
  just before its position through the same player, and markable like a
  manual position. The suggestions live in the page state only: a scan can
  be rerun on request, and the saved marks are unaffected either way. The
  scan reports scanning, no gaps and failure instead of ever implying a
  complete scan it did not finish.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelfWeb.Endpoint

  @impl Phoenix.LiveView
  def mount(%{"id" => id}, _session, socket) do
    audiobook = SoundShelfWeb.AudiobookLive.get_or_not_found!(id)

    if connected?(socket) do
      audiobook.id |> Library.audiobook_topic!() |> Endpoint.subscribe()
      Endpoint.subscribe(Library.chapter_backup_sweep_topic!())
    end

    socket =
      socket
      |> assign(:page_title, audiobook.title)
      |> assign(:audiobook, audiobook)
      |> assign(:marks, list_marks(audiobook))
      |> assign(:write_error, nil)
      |> assign(:scan, :idle)
      |> derive_write_state()

    {:ok, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("mark_start", params, socket) do
    socket =
      case position(params) do
        {:ok, position_ms} -> mark(socket, position_ms)
        :error -> failed_write(socket)
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("scan_gaps", _params, socket) do
    socket =
      if socket.assigns.write_state == :draft and socket.assigns.scan != :scanning do
        audiobook_id = socket.assigns.audiobook.id

        socket
        |> assign(:scan, :scanning)
        |> start_async(:gap_scan, fn -> scan_gaps(audiobook_id) end)
      else
        socket
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("save_chapters", _params, socket) do
    socket =
      case Library.save_chapters(socket.assigns.audiobook.id) do
        {:ok, %{outcome: :started}} ->
          socket
          |> assign(:write_error, nil)
          |> derive_write_state()

        {:ok, %{outcome: outcome}} ->
          failed_save(socket, outcome)

        {:error, _error} ->
          failed_save(socket, nil)
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("restore_original", _params, socket) do
    socket =
      case Library.restore_original(socket.assigns.audiobook.id) do
        {:ok, %{outcome: :started}} ->
          socket
          |> assign(:write_error, nil)
          |> derive_write_state()

        {:ok, %{outcome: outcome}} ->
          failed_restore(socket, outcome)

        {:error, _error} ->
          failed_restore(socket, nil)
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("unmark", %{"id" => mark_id}, socket) do
    socket =
      case Enum.find(socket.assigns.marks, &(&1.id == mark_id)) do
        nil ->
          failed_write(socket)

        mark ->
          case Library.unmark_chapter(mark) do
            :ok -> written(socket)
            {:error, _error} -> failed_write(socket)
          end
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info({:chapters_changed, audiobook_id}, socket) do
    socket =
      if audiobook_id == socket.assigns.audiobook.id do
        # The write job announced an attempt. The page reads everything
        # again: the derived write state is the only truth it shows.
        socket
        |> assign(:marks, list_marks(socket.assigns.audiobook))
        |> derive_write_state()
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:chapter_backups_swept}, socket) do
    # The sweep does not know which open page owns the backup it removed.
    # Re-deriving is cheap at monthly cadence, and the restore availability
    # is read from storage again rather than remembered.
    {:noreply, derive_write_state(socket)}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:gap_scan, {:ok, scan_result}, socket) do
    {:noreply, assign(socket, :scan, scan_result)}
  end

  def handle_async(:gap_scan, {:exit, _reason}, socket) do
    {:noreply, assign(socket, :scan, {:error, :scan_failed})}
  end

  # The scan resolves the owned master again — the resolution is cheap and
  # the position validation is the library's either way — and scans it on
  # the page's own budget. An unavailable master is a failed scan, never a
  # crash.
  defp scan_gaps(audiobook_id) do
    case Library.master_download(audiobook_id) do
      {:ok, %{outcome: :available, path: path}} -> Audio.scan_gaps(path)
      _unavailable -> {:error, :unavailable}
    end
  end

  # The position arrives from the page's own player hook as the current
  # playback time in milliseconds, or from a suggestion's own button as a
  # string. Anything that is not a finite positive position is a failed
  # write, never a crash and never a silent save.
  defp position(%{"position_ms" => position_ms})
       when is_integer(position_ms) and position_ms >= 0,
       do: {:ok, position_ms}

  defp position(%{"position_ms" => position_ms}) when is_float(position_ms) and position_ms >= 0,
    do: {:ok, trunc(position_ms)}

  defp position(%{"position_ms" => position_ms}) when is_binary(position_ms) do
    case Integer.parse(position_ms) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _invalid -> :error
    end
  end

  defp position(_params), do: :error

  # The write is validated by the library against the master itself. The
  # numbered list is read back after the write either way, because the
  # stored list is the only truth the page shows.
  defp mark(socket, position_ms) do
    case Library.mark_chapter(socket.assigns.audiobook.id, %{position_ms: position_ms}) do
      {:ok, _mark} -> written(socket)
      {:error, _error} -> failed_write(socket)
    end
  end

  defp written(socket) do
    socket
    |> assign(:marks, list_marks(socket.assigns.audiobook))
    |> assign(:write_error, nil)
  end

  defp failed_write(socket) do
    socket
    |> assign(:marks, list_marks(socket.assigns.audiobook))
    |> assign(:write_error, "The change could not be saved. Nothing was stored.")
  end

  # The save refusal is one fixed outcome. The write state is derived again
  # either way, because a saving refusal means a write is already in flight
  # and the page should show it.
  defp failed_save(socket, outcome) do
    socket
    |> assign(:write_error, save_error_message(outcome))
    |> derive_write_state()
  end

  defp save_error_message(:saving), do: "The chapters of this audiobook are already being saved."
  defp save_error_message(:no_marks), do: "Mark at least one chapter start before saving."
  defp save_error_message(:embedded_chapters), do: "The master already has embedded chapters."
  defp save_error_message(_outcome), do: "The chapters could not be saved. Nothing was written."

  # The restore refusal is one fixed outcome. The write state is derived
  # again either way: a no-backup refusal also hides the restore control.
  defp failed_restore(socket, outcome) do
    socket
    |> assign(:write_error, restore_error_message(outcome))
    |> derive_write_state()
  end

  defp restore_error_message(:saving), do: "A chapter operation is already in progress."

  defp restore_error_message(:no_backup),
    do: "The original backup is no longer available for this audiobook."

  defp restore_error_message(:not_saved), do: "This audiobook already has no embedded chapters."

  defp restore_error_message(_outcome), do: "The original file could not be restored."

  # The saved starts of the book, sorted by position. A read failure is a
  # failure of the page itself, never an empty list that looks like truth.
  defp list_marks(audiobook), do: Library.list_chapter_marks!(audiobook.id)

  # The write state of the book is derived, never stored: saving while the
  # queue owns a write job, restoring while a restore still has a chaptered
  # master to replace, saved when the master carries embedded chapters, and
  # a draft otherwise. Every derivation reads the master itself again, so
  # the page never shows a remembered intention as truth. The derive keeps
  # exactly what the rendering needs: the codec of a draft — the written
  # preview starts depend on it — the file's own chapters of a saved book
  # and the backup availability of the restore control.
  defp derive_write_state(socket) do
    socket
    |> assign(:write_state, :unavailable)
    |> assign(:codec, nil)
    |> assign(:restore_state, :unavailable)
    |> assign(
      :terminal_failure,
      chapter_write_state(socket.assigns.audiobook.id).terminal_failure
    )
    # The file chapters are a small list written once per derive and read
    # again after every write event; a stream or temporary assigns, which
    # reset between renders, would drop them.
    # credo:disable-for-next-line Soundcheck.Check.Refactor.TemporaryAssignCandidate
    |> assign(:file_chapters, [])
    |> assign_write_state()
  end

  # The file decides before the queue: chapters already embedded are the
  # finished write, even while the job's own bookkeeping is still settling
  # — the replacement is atomic, so embedded chapters are never a partial
  # state. Any active restore is restoring, whether the file is still
  # chaptered or the atomic replacement already happened: the job's ownership
  # still freezes the draft until settlement. Only a chapter write asks
  # whether the chapterless file still owes the write.
  defp assign_write_state(%{assigns: %{audiobook: audiobook}} = socket) do
    if audiobook.state == :ready do
      probe_write_state(socket)
    else
      assign(socket, :write_state, :not_ready)
    end
  end

  defp probe_write_state(%{assigns: %{audiobook: audiobook}} = socket) do
    case Library.master_download(audiobook.id) do
      {:ok, %{outcome: :available, path: path}} -> probe_state(socket, path)
      {:ok, _unavailable} -> assign(socket, :write_state, :unavailable)
      {:error, _error} -> assign(socket, :write_state, :unavailable)
    end
  end

  defp probe_state(socket, path) do
    case Audio.probe(path) do
      {:ok, media} -> media_state(socket, media)
      {:error, _reason} -> assign(socket, :write_state, :unavailable)
    end
  end

  defp media_state(%{assigns: %{audiobook: audiobook}} = socket, media) do
    operation = chapter_write_state(audiobook.id).active_operation

    case Map.get(media, :chapters) do
      chapters when chapters in [[], nil] ->
        socket
        |> assign(:write_state, chapterless_state(operation))
        |> assign(:codec, media.codec)

      embedded ->
        if operation == :restore do
          socket
          |> assign(:write_state, :restoring)
          |> assign(:file_chapters, normalize_chapters(embedded))
        else
          socket
          |> assign(:write_state, :saved)
          |> assign(:file_chapters, normalize_chapters(embedded))
          |> assign_restore_state(operation)
        end
    end
  end

  # A chapterless file with an active restore may already be restored, but
  # the queue still owns the draft until the job settles. A retrying restore
  # therefore stays restoring; only settlement may reveal the editable draft.
  defp chapterless_state(:write), do: :saving
  defp chapterless_state(:restore), do: :restoring
  defp chapterless_state(_operation), do: :draft

  # The restore control is available only when no chapter operation is
  # active and the book's own backup still exists. A missing backup is
  # distinct in the page; every other failure only makes restore unavailable.
  defp assign_restore_state(socket, operation) do
    state =
      if operation != nil do
        :unavailable
      else
        case Library.restore_original_status(socket.assigns.audiobook.id) do
          {:ok, %{outcome: :available}} -> :available
          {:ok, %{outcome: :no_backup}} -> :gone
          {:ok, _unavailable} -> :unavailable
          {:error, _error} -> :unavailable
        end
      end

    assign(socket, :restore_state, state)
  end

  # The file's own chapters for the read-only saved view: title and start,
  # in file order. A chapter without a title or a plausible interval is not
  # a chapter the write would have produced, and it is not shown as one.
  defp normalize_chapters(embedded) do
    Enum.flat_map(embedded, fn
      %{"start_time" => start, "tags" => %{"title" => title}} when is_binary(title) ->
        case Float.parse(start) do
          {seconds, ""} -> [%{start: seconds, title: title}]
          _invalid -> []
        end

      _unsupported ->
        []
    end)
  end

  # The chapters the write would carry for the current draft marks: what
  # the review lists and what the file will carry, one derivation for both.
  defp preview_chapters(marks, codec) do
    positions_ms = Enum.map(marks, & &1.position_ms)
    {:ok, chapters} = Library.chapter_write_plan(positions_ms, codec)
    chapters
  end

  defp chapter_write_state(audiobook_id) do
    {:ok, state} = Library.chapter_write_state(audiobook_id)
    state
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p><.link href={~p"/audiobooks/#{@audiobook.id}"} class="link">Back to the audiobook</.link></p>

      <h1 class="text-xl font-semibold break-words">Chapter helper</h1>
      <p class="text-sm text-base-content/70">
        {@audiobook.title} — mark chapter starts by ear. Marks are stored as you make them; nothing is written to the audio file.
      </p>

      <div :if={@write_state == :not_ready} id="chapters-ineligible" class="mt-4 text-sm">
        <p class="font-medium">The chapter helper needs a finished audiobook.</p>
        <p class="text-base-content/70">Wait for the import to finish before marking chapters.</p>
      </div>

      <div :if={@write_state == :unavailable} id="chapters-unavailable" class="mt-4 text-sm">
        <p class="font-medium">This audiobook's audio file is not available right now.</p>
        <p class="text-base-content/70">Please try again later.</p>
      </div>

      <div
        :if={@terminal_failure}
        id="chapter-operation-failed"
        role="alert"
        class="mt-4 text-sm text-error"
      >
        {terminal_failure_message(@terminal_failure)}
      </div>

      <div :if={@write_state == :saved} id="chapters-saved" class="mt-4 text-sm">
        <p class="font-medium">The chapters are saved in the audio file.</p>
        <p class="text-base-content/70">
          The marked starts are read-only while these chapters are in the file.
        </p>

        <div :if={@restore_state == :available} id="chapter-restore-available" class="mt-2">
          <p class="text-base-content/70">
            The original file is kept as a backup for 30 days after saving. Restoring it replaces the chaptered file and makes the saved marks editable again.
          </p>
          <button
            id="restore-original-button"
            type="button"
            phx-click="restore_original"
            data-confirm="Restore the original file? This replaces the chaptered file. The saved chapter marks stay stored and become editable again."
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

        <ol id="file-chapters" class="mt-2 space-y-1">
          <li
            :for={chapter <- @file_chapters}
            id={"file-chapter-#{chapter.title |> String.replace(" ", "-")}"}
            class="flex flex-wrap items-center gap-2"
          >
            <span class="font-medium">{chapter.title}</span>
            <span class="text-sm text-base-content/70">
              {format_position(round(chapter.start * 1000))}
            </span>
          </li>
        </ol>
      </div>

      <div :if={@write_state == :restoring} id="chapters-restoring" class="mt-4 text-sm">
        <p class="font-medium">Restoring the original audio file…</p>
        <p class="text-base-content/70">
          The marked starts are frozen while the restore runs. This takes a few seconds.
        </p>
      </div>

      <div :if={@write_state == :saving} id="chapters-saving" class="mt-4 text-sm">
        <p class="font-medium">Saving the chapters into the audio file…</p>
        <p class="text-base-content/70">
          The marked starts are frozen while the write runs. This takes a few seconds.
        </p>
        <ol id="saving-marks" class="mt-2 space-y-1">
          <li
            :for={{mark, number} <- Enum.with_index(@marks, 1)}
            id={"saving-mark-#{mark.id}"}
            class="flex flex-wrap items-center gap-2"
          >
            <span class="font-medium">Chapter {number}</span>
            <span class="text-sm text-base-content/70">{format_position(mark.position_ms)}</span>
          </li>
        </ol>
      </div>

      <div :if={@write_state == :draft} id="chapter-helper" phx-hook="ChapterPlayer" class="mt-4">
        <div id="chapter-player" phx-update="ignore">
          <audio
            id="chapter-audio"
            controls
            preload="metadata"
            src={~p"/audiobooks/#{@audiobook.id}/preview"}
            class="w-full"
          ></audio>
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

        <p
          :if={@write_error}
          id="chapter-write-error"
          role="alert"
          class="mt-2 text-sm text-error"
        >
          {@write_error}
        </p>

        <section id="chapter-scan-section" class="mt-4">
          <h2 class="text-lg font-medium">Quiet gap suggestions</h2>
          <p class="text-sm text-base-content/70">
            Scan the audio for quiet gaps; the end of each gap is a candidate chapter start.
          </p>

          <div class="mt-2 flex flex-wrap items-center gap-2">
            <button
              id="scan-gaps-button"
              type="button"
              phx-click="scan_gaps"
              disabled={@scan == :scanning}
              class="btn btn-sm"
            >
              {scan_button_label(@scan)}
            </button>
            <span
              :if={@scan == :scanning}
              id="chapter-scan-scanning"
              role="status"
              class="text-sm text-base-content/70"
            >
              Scanning the audio for quiet gaps…
            </span>
          </div>

          <p
            :if={scan_failed?(@scan)}
            id="chapter-scan-failed"
            role="alert"
            class="mt-2 text-sm text-error"
          >
            The scan could not be completed. No suggestions are available this time.
          </p>

          <div :if={scan_done?(@scan)}>
            <p :if={scan_suggestions(@scan) == []} id="chapter-scan-empty" class="mt-2 text-sm">
              No quiet gaps found.
            </p>

            <p :if={scan_truncated?(@scan)} id="chapter-scan-truncated" class="mt-2 text-sm">
              More quiet gaps were found than can be shown; only the first ones are listed.
            </p>

            <ol id="chapter-suggestions" class="mt-2 space-y-2">
              <li id="suggestion-0" class="flex flex-wrap items-center gap-2">
                <span class="text-sm">0:00 — the start of the book</span>
                <button
                  type="button"
                  data-preview-ms="0"
                  class="btn btn-sm"
                >
                  Preview
                </button>
                <button
                  type="button"
                  phx-click="mark_start"
                  phx-value-position_ms="0"
                  class="btn btn-sm"
                >
                  Mark
                </button>
              </li>
              <li
                :for={position_ms <- scan_suggestions(@scan)}
                id={"suggestion-#{position_ms}"}
                class="flex flex-wrap items-center gap-2"
              >
                <span class="text-sm">{format_position(position_ms)}</span>
                <button
                  type="button"
                  data-preview-ms={position_ms}
                  class="btn btn-sm"
                >
                  Preview
                </button>
                <button
                  type="button"
                  phx-click="mark_start"
                  phx-value-position_ms={position_ms}
                  class="btn btn-sm"
                >
                  Mark
                </button>
              </li>
            </ol>
          </div>
        </section>

        <section id="chapter-marks-section" class="mt-4">
          <h2 class="text-lg font-medium">Marked starts</h2>
          <p :if={@marks == []} id="chapter-marks-empty" class="text-sm text-base-content/70">
            No chapter starts marked yet.
          </p>
          <ol :if={@marks != []} id="chapter-marks" class="space-y-2">
            <li
              :for={{mark, number} <- Enum.with_index(@marks, 1)}
              id={"mark-#{mark.id}"}
              class="flex flex-wrap items-center gap-2"
            >
              <span class="font-medium">Chapter {number}</span>
              <span class="text-sm text-base-content/70">{format_position(mark.position_ms)}</span>
              <button
                type="button"
                phx-click="unmark"
                phx-value-id={mark.id}
                class="btn btn-sm"
              >
                Unmark
              </button>
            </li>
          </ol>
        </section>

        <section :if={@marks != []} id="chapter-save-section" class="mt-6">
          <h2 class="text-lg font-medium">Save chapters to the file</h2>
          <p class="text-sm text-base-content/70">
            This writes the chapters into the audio file itself, in place. The audio, the tags and
            the artwork stay exactly as they are — nothing is re-encoded. The original file is
            kept as a backup for 30 days; restoring it makes the saved marks editable again.
          </p>
          <ol id="save-preview" class="mt-2 space-y-1">
            <li
              :for={chapter <- preview_chapters(@marks, @codec)}
              id={"save-preview-#{chapter.title |> String.replace(" ", "-")}"}
              class="flex flex-wrap items-center gap-2"
            >
              <span class="font-medium">{chapter.title}</span>
              <span class="text-sm text-base-content/70">
                starts at {format_position(round(chapter.start * 1000))}
              </span>
            </li>
          </ol>
          <div class="mt-3">
            <button
              id="save-chapters-button"
              type="button"
              phx-click="save_chapters"
              class="btn btn-primary"
            >
              Save chapters to file
            </button>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp terminal_failure_message(:write) do
    "The chapters could not be saved. The save failed before completion; the file state shown here is the actual file."
  end

  defp terminal_failure_message(:restore) do
    "The original file could not be restored. The restore failed before completion; the file state shown here is the actual file."
  end

  # The scan states the page distinguishes: scanning, done, failed and not
  # yet run. A finished scan is the substrate's own result; its suggestions
  # reach the page in milliseconds, the unit every mark uses.
  defp scan_button_label(:scanning), do: "Scanning…"
  defp scan_button_label(:idle), do: "Scan for quiet gaps"
  defp scan_button_label(_finished), do: "Scan again"

  defp scan_done?({:ok, _result}), do: true
  defp scan_done?(_scan), do: false

  defp scan_failed?({:error, _reason}), do: true
  defp scan_failed?(_scan), do: false

  defp scan_truncated?({:ok, %{truncated: truncated}}), do: truncated
  defp scan_truncated?(_scan), do: false

  defp scan_suggestions({:ok, %{suggestions: suggestions}}) do
    Enum.map(suggestions, &round(&1 * 1000))
  end

  defp scan_suggestions(_scan), do: []

  # The playback position, rounded to the second and formatted as h:mm:ss.
  defp format_position(position_ms) do
    seconds = round(position_ms / 1000)
    hours = div(seconds, 3600)
    minutes = seconds |> div(60) |> rem(60)
    rest = rem(seconds, 60)

    if hours > 0 do
      "#{hours}:#{pad(minutes)}:#{pad(rest)}"
    else
      "#{minutes}:#{pad(rest)}"
    end
  end

  defp pad(number), do: number |> Integer.to_string() |> String.pad_leading(2, "0")
end
