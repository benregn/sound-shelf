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

  @impl Phoenix.LiveView
  def mount(%{"id" => id}, _session, socket) do
    audiobook = SoundShelfWeb.AudiobookLive.get_or_not_found!(id)

    socket =
      socket
      |> assign(:page_title, audiobook.title)
      |> assign(:audiobook, audiobook)
      |> assign(:eligibility, eligibility(audiobook))
      |> assign(:marks, list_marks(audiobook))
      |> assign(:write_error, nil)
      |> assign(:scan, :idle)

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
      if socket.assigns.eligibility == :eligible and socket.assigns.scan != :scanning do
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

  # The saved starts of the book, sorted by position. A read failure is a
  # failure of the page itself, never an empty list that looks like truth.
  defp list_marks(audiobook), do: Library.list_chapter_marks!(audiobook.id)

  # The helper is usable for a ready audiobook whose owned master can be
  # resolved and probed and that carries no embedded chapters. Every other
  # book gets a fixed explanation instead of the player.
  defp eligibility(%{state: state}) when state != :ready, do: :not_ready

  defp eligibility(audiobook) do
    case Library.master_download(audiobook.id) do
      {:ok, %{outcome: :available, path: path}} -> probe_eligibility(path)
      {:ok, _unavailable} -> :unavailable
      {:error, _error} -> :unavailable
    end
  end

  defp probe_eligibility(path) do
    case Audio.probe(path) do
      {:ok, media} ->
        case Map.get(media, :chapters) do
          chapters when chapters in [[], nil] -> :eligible
          _embedded -> :embedded_chapters
        end

      {:error, _reason} ->
        :unavailable
    end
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

      <div :if={@eligibility == :not_ready} id="chapters-ineligible" class="mt-4 text-sm">
        <p class="font-medium">The chapter helper needs a finished audiobook.</p>
        <p class="text-base-content/70">Wait for the import to finish before marking chapters.</p>
      </div>

      <div :if={@eligibility == :unavailable} id="chapters-unavailable" class="mt-4 text-sm">
        <p class="font-medium">This audiobook's audio file is not available right now.</p>
        <p class="text-base-content/70">Please try again later.</p>
      </div>

      <div :if={@eligibility == :embedded_chapters} id="chapters-embedded" class="mt-4 text-sm">
        <p class="font-medium">This audiobook already has chapters.</p>
        <p class="text-base-content/70">The chapter helper is for books without embedded chapters.</p>
      </div>

      <div :if={@eligibility == :eligible} id="chapter-helper" phx-hook="ChapterPlayer" class="mt-4">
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
      </div>
    </Layouts.app>
    """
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
