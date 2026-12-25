defmodule SoundShelfWeb.AudiobookLive.Chapters do
  @moduledoc """
  The chapter helper of one audiobook: find, compare, mark, review, save and
  restore chapter starts by ear.

  Draft marks are stored by the library before the page acknowledges them.
  Scan suggestions are only suggestions: a quiet gap becomes a chapter start
  when the listener marks it. A completed scan is cached in the browser for
  the exact master file identity it scanned, so reopening the page can
  restore the review without trusting a path, title or in-flight state from
  the browser. Saving and restoring remain durable queue operations; the
  page derives their state from the latest job and probes the actual master
  again instead of presenting a remembered intention as truth.
  """

  use SoundShelfWeb, :live_view

  import SoundShelfWeb.AudiobookLive.ChapterComponents,
    only: [
      draft_helper: 1,
      saved_chapters: 1,
      restoring_chapters: 1,
      saving_chapters: 1,
      format_position_ms: 1
    ]

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelfWeb.Endpoint

  @scan_cache_version 1
  @scan_cache_limit 150
  @write_refresh_interval 10_000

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
      |> assign(:write_notice, nil)
      |> assign(:scan_activity, :idle)
      |> assign(:scan_result, nil)
      |> assign(:scan_error, nil)
      |> assign(:scan_run, nil)
      |> assign(:observed_operation, nil)
      |> assign(:write_refresh_timer, nil)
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

  def handle_event("scan_gaps", _params, socket) do
    socket =
      if socket.assigns.write_state == :draft and socket.assigns.scan_activity != :running do
        audiobook_id = socket.assigns.audiobook.id
        identity = socket.assigns.master_identity || %{token: nil, duration_ms: nil}

        run = %{
          ref: make_ref(),
          token: identity.token,
          duration_ms: identity.duration_ms
        }

        socket
        |> assign(:scan_activity, :running)
        |> assign(:scan_error, nil)
        |> assign(:scan_run, run)
        |> start_async(:gap_scan, fn -> scan_gaps(audiobook_id, run) end)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("load_chapter_scan", params, socket) do
    socket =
      if cache_load_eligible?(socket.assigns) do
        case valid_cached_scan(
               params,
               socket.assigns.master_identity,
               socket.assigns.audiobook.id
             ) do
          {:ok, scan} ->
            assign(socket,
              scan_result: %{
                positions_ms: scan.positions_ms,
                total: scan.total,
                truncated: scan.truncated,
                source: :reopened,
                identity_token: socket.assigns.master_identity.token
              }
            )

          :error ->
            socket
        end
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("save_chapters", _params, socket) do
    socket =
      case Library.save_chapters(socket.assigns.audiobook.id) do
        {:ok, %{outcome: :started}} ->
          socket
          |> assign(:write_error, nil)
          |> assign(:write_notice, nil)
          |> derive_write_state()

        {:ok, %{outcome: outcome}} ->
          failed_save(socket, outcome)

        {:error, _error} ->
          failed_save(socket, nil)
      end

    {:noreply, socket}
  end

  def handle_event("restore_original", _params, socket) do
    socket =
      case Library.restore_original(socket.assigns.audiobook.id) do
        {:ok, %{outcome: :started}} ->
          socket
          |> assign(:write_error, nil)
          |> assign(:write_notice, nil)
          |> derive_write_state()

        {:ok, %{outcome: outcome}} ->
          failed_restore(socket, outcome)

        {:error, _error} ->
          failed_restore(socket, nil)
      end

    {:noreply, socket}
  end

  def handle_event("unmark", %{"id" => mark_id}, socket) do
    socket =
      case Enum.find(socket.assigns.marks, &(&1.id == mark_id)) do
        nil ->
          failed_write(socket)

        mark ->
          case Library.unmark_chapter(mark) do
            :ok ->
              written(
                socket,
                "Unmarked the chapter start at #{format_position_ms(mark.position_ms)}."
              )

            {:error, _error} ->
              failed_write(socket)
          end
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info({:chapters_changed, audiobook_id}, socket) do
    socket =
      if audiobook_id == socket.assigns.audiobook.id do
        refresh_chapter_truth(socket)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_info({:chapter_backups_swept}, socket) do
    # The sweep does not know which open page owns the backup it removed.
    # Re-deriving is cheap at monthly cadence, and restore availability is
    # read from storage again rather than remembered.
    {:noreply, derive_write_state(socket)}
  end

  def handle_info({:refresh_chapter_write, token}, socket) do
    socket =
      case socket.assigns.write_refresh_timer do
        %{token: ^token} ->
          socket
          |> assign(:write_refresh_timer, nil)
          |> refresh_chapter_truth()

        _stale_timer ->
          socket
      end

    {:noreply, socket}
  end

  def handle_info(_other, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:gap_scan, {:ok, {:ok, scan_result, run}}, socket) do
    socket = accept_scan_result(socket, scan_result, run)
    {:noreply, socket}
  end

  def handle_async(:gap_scan, {:ok, {:error, reason, run}}, socket) do
    socket = reject_scan_result(socket, reason, run)
    {:noreply, socket}
  end

  def handle_async(:gap_scan, {:exit, _reason}, socket) do
    {:noreply, scan_failed(socket, :scan_failed)}
  end

  @impl Phoenix.LiveView
  def terminate(_reason, socket) do
    case socket.assigns[:write_refresh_timer] do
      %{timer: timer} -> Process.cancel_timer(timer)
      _none -> :ok
    end

    :ok
  end

  # The scan resolves the owned master immediately before and after the
  # bounded FFmpeg pass. A cacheable scan starts only for the file identity
  # the page derived from the trusted probe; a scan whose identity cannot be
  # statted at all remains uncached but does not block ordinary scanning.
  defp scan_gaps(audiobook_id, run) do
    case scan_master_path(audiobook_id) do
      {:ok, path} ->
        case check_scan_identity(path, run) do
          :ok -> scan_checked_path(path, run)
          :error -> {:error, :audio_changed, run}
        end

      {:error, reason} ->
        {:error, reason, run}
    end
  end

  defp scan_master_path(audiobook_id) do
    case Library.master_download(audiobook_id) do
      {:ok, %{outcome: :available, path: path}} -> {:ok, path}
      _unavailable -> {:error, :unavailable}
    end
  end

  defp scan_checked_path(path, run) do
    scan_result = Audio.scan_gaps(path)

    case check_scan_identity(path, run) do
      :ok ->
        case scan_result do
          {:ok, result} -> {:ok, result, run}
          {:error, reason} -> {:error, reason, run}
        end

      :error ->
        {:error, :audio_changed, run}
    end
  end

  # A run that began without a file identity is deliberately uncacheable.
  # The trusted path resolution is still enough for ordinary scanning; a run
  # that began with an identity must find exactly that identity again.
  defp check_scan_identity(_path, %{token: nil}), do: :ok

  defp check_scan_identity(path, %{token: token}) do
    case file_identity_token(path) do
      {:ok, ^token} -> :ok
      _different_or_missing -> :error
    end
  end

  defp accept_scan_result(socket, scan_result, run) do
    cond do
      not current_scan_run?(socket, run) ->
        socket

      socket.assigns.write_state != :draft ->
        clear_scan_run(socket)

      scan_identity_current?(socket, run) ->
        normalized = normalize_scan_result(scan_result, run)

        socket
        |> assign(:scan_activity, :idle)
        |> assign(:scan_error, nil)
        |> assign(:scan_run, nil)
        |> assign(:scan_result, normalized)
        |> push_scan_cache(normalized, run)

      true ->
        refresh_changed_scan(socket)
    end
  end

  defp reject_scan_result(socket, reason, run) do
    cond do
      not current_scan_run?(socket, run) ->
        socket

      socket.assigns.write_state != :draft ->
        clear_scan_run(socket)

      reason == :audio_changed ->
        refresh_changed_scan(socket)

      scan_identity_current?(socket, run) ->
        scan_failed(socket, reason)

      true ->
        refresh_changed_scan(socket)
    end
  end

  defp refresh_changed_scan(socket) do
    socket
    |> scan_changed()
    |> assign(:scan_result, nil)
    |> derive_write_state()
  end

  defp current_scan_run?(socket, run) do
    case socket.assigns.scan_run do
      %{ref: ref} -> ref == run.ref
      _no_run -> false
    end
  end

  defp scan_identity_current?(socket, %{token: nil}), do: socket.assigns.write_state == :draft

  defp scan_identity_current?(socket, %{token: token}) do
    socket.assigns.write_state == :draft and
      not is_nil(socket.assigns.master_identity) and
      socket.assigns.master_identity.token == token
  end

  defp clear_scan_run(socket) do
    socket
    |> assign(:scan_activity, :idle)
    |> assign(:scan_run, nil)
  end

  defp scan_failed(socket, reason) do
    socket
    |> assign(:scan_activity, :failed)
    |> assign(:scan_error, reason)
    |> assign(:scan_run, nil)
  end

  defp scan_changed(socket) do
    socket
    |> assign(:scan_activity, :failed)
    |> assign(:scan_error, :audio_changed)
    |> assign(:scan_run, nil)
  end

  # The scanner reports seconds; the UI keeps whole milliseconds everywhere.
  # Rounding happens once here, then zero, duplicates and positions outside
  # the probed duration are dropped. The scanner's own total and truncation
  # are preserved because they describe the complete detector pass, not only
  # the rows normalized for display.
  defp normalize_scan_result(result, run) do
    positions_ms =
      result.suggestions
      |> Enum.map(&round(&1 * 1000))
      |> Enum.filter(&(&1 > 0 and inside_scan_duration?(&1, run.duration_ms)))
      |> Enum.sort()
      |> Enum.dedup()

    %{
      positions_ms: positions_ms,
      total: result.total,
      truncated: result.truncated,
      source: :fresh,
      identity_token: run.token
    }
  end

  defp inside_scan_duration?(_position_ms, nil), do: true
  defp inside_scan_duration?(position_ms, duration_ms), do: position_ms < duration_ms

  defp push_scan_cache(socket, _scan, %{token: nil}), do: socket

  defp push_scan_cache(socket, scan, %{token: token}) do
    push_event(socket, "store_chapter_scan", %{
      "version" => @scan_cache_version,
      "book_id" => socket.assigns.audiobook.id,
      "master_token" => token,
      "positions_ms" => scan.positions_ms,
      "total" => scan.total,
      "truncated" => scan.truncated
    })
  end

  # The browser cache is input, never state. It is accepted only for an idle
  # draft with no scan result and only when every value matches the currently
  # probed file identity and duration.
  defp cache_load_eligible?(assigns) do
    assigns.write_state == :draft and assigns.scan_activity == :idle and
      is_nil(assigns.scan_result) and not is_nil(assigns.master_identity) and
      is_binary(assigns.master_identity.token)
  end

  defp valid_cached_scan(params, identity, audiobook_id) when is_map(params) do
    with true <- params["version"] == @scan_cache_version,
         true <- params["book_id"] == audiobook_id,
         true <- params["master_token"] == identity.token,
         positions when is_list(positions) <- params["positions_ms"],
         true <- length(positions) <= @scan_cache_limit,
         true <- valid_cached_positions?(positions, identity.duration_ms),
         total when is_integer(total) and total >= length(positions) <- params["total"],
         truncated when is_boolean(truncated) <- params["truncated"],
         true <- not truncated or total > length(positions) do
      {:ok, %{positions_ms: positions, total: total, truncated: truncated}}
    else
      _invalid -> :error
    end
  end

  defp valid_cached_scan(_params, _identity, _audiobook_id), do: :error

  defp valid_cached_positions?(positions, duration_ms) do
    Enum.all?(positions, &(is_integer(&1) and &1 > 0 and &1 < duration_ms)) and
      strictly_increasing?(positions)
  end

  defp strictly_increasing?([first, second | rest]),
    do: first < second and strictly_increasing?([second | rest])

  defp strictly_increasing?(_positions), do: true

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
      {:ok, _mark} ->
        written(socket, "Marked the chapter start at #{format_position_ms(position_ms)}.")

      {:error, _error} ->
        failed_write(socket)
    end
  end

  defp written(socket, notice) do
    socket
    |> assign(:marks, list_marks(socket.assigns.audiobook))
    |> assign(:write_error, nil)
    |> assign(:write_notice, notice)
  end

  defp failed_write(socket) do
    socket
    |> assign(:marks, list_marks(socket.assigns.audiobook))
    |> assign(:write_error, "The change could not be saved. Nothing was stored.")
    |> assign(:write_notice, nil)
  end

  # The save refusal is one fixed outcome. The write state is derived again
  # either way, because a saving refusal means a write is already in flight
  # and the page should show it.
  defp failed_save(socket, outcome) do
    socket
    |> assign(:write_error, save_error_message(outcome))
    |> assign(:write_notice, nil)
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
    |> assign(:write_notice, nil)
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

  defp refresh_chapter_truth(socket) do
    socket
    |> assign(:marks, list_marks(socket.assigns.audiobook))
    |> derive_write_state()
  end

  # The write state of the book is derived, never stored. The latest job row
  # is read once for the whole derivation; the file itself is probed again,
  # and restore availability is read from storage only when no operation
  # owns the book.
  defp derive_write_state(socket) do
    job_state = chapter_write_state(socket.assigns.audiobook.id)

    socket
    |> assign(:write_state, :unavailable)
    |> assign(:codec, nil)
    |> assign(:restore_state, :unavailable)
    |> assign(:terminal_failure, job_state.terminal_failure)
    |> assign(:chapter_job, job_state)
    |> assign(:file_chapters, [])
    |> assign(:file_has_chapters, false)
    |> assign(:master_identity, nil)
    |> assign(:master_duration_seconds, nil)
    |> observe_active_operation(job_state)
    |> assign_write_state(job_state)
    |> clear_notice_outside_draft()
    |> reconcile_scan_state()
    |> assign_operation_state(job_state)
    |> manage_write_refresh()
  end

  defp clear_notice_outside_draft(%{assigns: %{write_state: :draft}} = socket), do: socket
  defp clear_notice_outside_draft(socket), do: assign(socket, :write_notice, nil)

  defp observe_active_operation(socket, job_state) do
    if job_state.active_operation && job_state.job_id do
      assign(socket, :observed_operation, %{
        id: job_state.job_id,
        operation: job_state.active_operation
      })
    else
      socket
    end
  end

  # The file decides before the queue: chapters already embedded are the
  # finished file shape, even while the job's own bookkeeping is still
  # settling. Any active restore is restoring whether the file is still
  # chaptered or the atomic replacement already happened; ownership still
  # freezes the draft until settlement.
  defp assign_write_state(%{assigns: %{audiobook: audiobook}} = socket, job_state) do
    if audiobook.state == :ready do
      probe_write_state(socket, job_state)
    else
      assign(socket, :write_state, :not_ready)
    end
  end

  defp probe_write_state(%{assigns: %{audiobook: audiobook}} = socket, job_state) do
    case Library.probed_master(audiobook.id) do
      {:ok, %{outcome: :available, media: media, path: path}} ->
        media_state(socket, media, path, job_state)

      {:ok, _unavailable} ->
        assign(socket, :write_state, :unavailable)

      {:error, _error} ->
        assign(socket, :write_state, :unavailable)
    end
  end

  defp media_state(socket, media, path, job_state) do
    identity = master_identity(path, media)

    socket =
      socket
      |> assign(:master_identity, identity)
      |> assign(:master_duration_seconds, identity.duration_seconds)

    case Map.get(media, :chapters) do
      chapters when chapters in [[], nil] ->
        socket
        |> assign(:write_state, chapterless_state(job_state.active_operation))
        |> assign(:codec, media.codec)

      embedded ->
        if job_state.active_operation == :restore do
          socket
          |> assign(:write_state, :restoring)
          |> assign(:file_chapters, normalize_chapters(embedded))
          |> assign(:file_has_chapters, true)
        else
          socket
          |> assign(:write_state, :saved)
          |> assign(:file_chapters, normalize_chapters(embedded))
          |> assign(:file_has_chapters, true)
          |> assign_restore_state(job_state.active_operation)
        end
    end
  end

  # The original's inode and modification time survive backup and restore.
  # Include subsecond mtime so ordinary same-second edits invalidate the cache;
  # metadata deliberately preserved by an external editor can still collide.
  defp master_identity(path, media) do
    duration_seconds = media.duration
    duration_ms = round(duration_seconds * 1000)

    token =
      case file_identity_token(path) do
        {:ok, token} -> token
        :error -> nil
      end

    %{token: token, duration_seconds: duration_seconds, duration_ms: duration_ms}
  end

  defp file_identity_token(path) do
    with {:ok, %File.Stat{type: :regular} = stat} <- File.lstat(path, time: :posix),
         {:ok, mtime} <- precise_mtime(path),
         {:ok, ^stat} <- File.lstat(path, time: :posix) do
      identity = {stat.major_device, stat.minor_device, stat.inode, stat.size, mtime}

      {:ok,
       identity
       |> :erlang.term_to_binary()
       |> then(&:crypto.hash(:sha256, &1))
       |> Base.encode16(case: :lower)}
    else
      _missing_or_changed -> :error
    end
  end

  defp precise_mtime(path) do
    command =
      case :os.type() do
        {:unix, :darwin} -> {"/usr/bin/stat", ["-f", "%.9Fm", "--", path]}
        {:unix, :linux} -> {System.find_executable("stat"), ["-c", "%y", "--", path]}
        _other -> {nil, []}
      end

    case command do
      {nil, _args} ->
        :error

      {executable, args} ->
        case Audio.run(executable, args, timeout: 1_000, output_limit: 256) do
          {:ok, %{stdout: mtime}} -> {:ok, String.trim(mtime)}
          _error -> :error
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

  # A scan result belongs to exactly one file identity. Re-derivation drops
  # an in-memory result it can no longer match, without touching the browser
  # cache; a later restore can make that cache entry current again. A running
  # scan whose identity disappeared is failed once here, and its late async
  # result is ignored through the cleared run reference.
  defp reconcile_scan_state(socket) do
    identity = socket.assigns.master_identity
    result = socket.assigns.scan_result
    run = socket.assigns.scan_run

    socket =
      if stale_scan_result?(result, identity) do
        assign(socket, :scan_result, nil)
      else
        socket
      end

    if stale_scan_run?(run, identity) and socket.assigns.scan_activity == :running do
      scan_changed(socket)
    else
      socket
    end
  end

  defp stale_scan_result?(nil, _identity), do: false

  defp stale_scan_result?(_result, nil), do: false

  defp stale_scan_result?(_result, %{token: nil}), do: false

  defp stale_scan_result?(result, identity) do
    result.identity_token != identity.token
  end

  defp stale_scan_run?(nil, _identity), do: false

  defp stale_scan_run?(%{token: nil}, _identity), do: false

  defp stale_scan_run?(%{token: token}, identity) do
    is_nil(identity) or identity.token != token
  end

  # The job projection is display-only. Active work announces its phase;
  # terminal work announces success only when the same job observed while
  # active settled as completed and the fresh file probe confirms the shape
  # that operation owed. Cancelled and discarded jobs are file-state alerts,
  # never inferred success or failure of the bytes themselves.
  defp assign_operation_state(socket, job_state) do
    status = operation_status(socket.assigns, job_state)
    alert = operation_alert(socket.assigns, job_state)

    socket
    |> assign(:operation_status, status)
    |> assign(:operation_alert, alert)
  end

  defp operation_status(assigns, job_state) do
    cond do
      job_state.active_operation && job_state.job_id ->
        %{
          kind: :active,
          message: active_operation_message(job_state, assigns.write_state)
        }

      successful_operation?(assigns, job_state) ->
        %{
          kind: :success,
          message: successful_operation_message(job_state.terminal_operation)
        }

      true ->
        %{kind: :idle, message: "No chapter file operation is running."}
    end
  end

  defp successful_operation?(assigns, job_state) do
    observed = assigns.observed_operation

    job_state.terminal_outcome == :completed and not is_nil(observed) and
      observed.id == job_state.job_id and observed.operation == job_state.terminal_operation and
      operation_file_confirmed?(job_state.terminal_operation, assigns.write_state)
  end

  defp operation_file_confirmed?(:write, :saved), do: true
  defp operation_file_confirmed?(:restore, :draft), do: true
  defp operation_file_confirmed?(_operation, _write_state), do: false

  defp active_operation_message(job_state, write_state) do
    operation =
      if job_state.active_operation == :restore,
        do: "Restoring the original file",
        else: "Saving chapters"

    phase = active_phase_message(job_state.active_phase)

    probe =
      if write_state == :unavailable, do: " The file could not be checked just now.", else: ""

    "#{operation} is #{phase} (job #{job_state.job_id}).#{probe}"
  end

  defp active_phase_message(:queued), do: "queued"
  defp active_phase_message(:running), do: "running"
  defp active_phase_message(:waiting_to_retry), do: "waiting to retry"
  defp active_phase_message(:paused), do: "paused"
  defp active_phase_message(_phase), do: "in progress"

  defp successful_operation_message(:write), do: "The chapters were saved in the audio file."

  defp successful_operation_message(:restore),
    do: "The original file was restored; the saved marks are editable again."

  defp operation_alert(assigns, job_state) do
    if job_state.terminal_outcome in [:discarded, :cancelled] do
      terminal_operation_message(
        job_state.terminal_operation,
        job_state.terminal_outcome,
        assigns.write_state
      )
    end
  end

  defp terminal_operation_message(operation, outcome, :unavailable) do
    operation_text = if operation == :restore, do: "restore", else: "save"
    outcome_text = if outcome == :cancelled, do: "was cancelled", else: "was discarded"

    "The #{operation_text} job #{outcome_text}; the file state could not be checked."
  end

  defp terminal_operation_message(:write, outcome, :saved) do
    outcome_text = if outcome == :cancelled, do: "was cancelled", else: "was discarded"

    "The save job #{outcome_text}; the file currently has embedded chapters."
  end

  defp terminal_operation_message(:write, outcome, _write_state) do
    outcome_text = if outcome == :cancelled, do: "was cancelled", else: "was discarded"

    "The chapters could not be saved. The save job #{outcome_text}; the file state shown here is the actual file."
  end

  defp terminal_operation_message(:restore, outcome, :draft) do
    outcome_text = if outcome == :cancelled, do: "was cancelled", else: "was discarded"

    "The original file could not be confirmed as restored. The restore job #{outcome_text}; the file currently has no embedded chapters, and the stored marks are editable."
  end

  defp terminal_operation_message(:restore, outcome, _write_state) do
    outcome_text = if outcome == :cancelled, do: "was cancelled", else: "was discarded"

    "The original file could not be restored. The restore job #{outcome_text}; the file state shown here is the actual file."
  end

  # While the queue owns an operation, one token-guarded timer takes the
  # same full read-only refresh as a broadcast. The next tick exists only
  # after that refresh returns and the operation is still active.
  defp manage_write_refresh(socket) do
    active? = socket.assigns.chapter_job.active_operation != nil
    timer = socket.assigns.write_refresh_timer

    cond do
      not connected?(socket) ->
        socket

      active? and timer == nil ->
        schedule_write_refresh(socket)

      not active? and timer != nil ->
        Process.cancel_timer(timer.timer)
        assign(socket, :write_refresh_timer, nil)

      true ->
        socket
    end
  end

  defp schedule_write_refresh(socket) do
    token = make_ref()
    timer = Process.send_after(self(), {:refresh_chapter_write, token}, @write_refresh_interval)
    assign(socket, :write_refresh_timer, %{token: token, timer: timer})
  end

  # The file's own chapters for the read-only saved view. Titles and starts
  # are required; ends and durations are shown only when the probe carries
  # valid values, never invented from the next row.
  defp normalize_chapters(embedded) do
    embedded
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {chapter, number} ->
      with %{"start_time" => start_value, "tags" => %{"title" => title}} <- chapter,
           true <- is_binary(title),
           start when is_number(start) <- chapter_time(start_value) do
        end_seconds = chapter_time(Map.get(chapter, "end_time"))

        [
          %{
            number: number,
            start: start,
            end: end_seconds,
            title: title
          }
        ]
      else
        _unsupported -> []
      end
    end)
  end

  defp chapter_time(value) when is_number(value) and value >= 0, do: value

  defp chapter_time(value) when is_binary(value) do
    case Float.parse(value) do
      {seconds, ""} when seconds >= 0 -> seconds
      _invalid -> nil
    end
  end

  defp chapter_time(_value), do: nil

  defp chapter_write_state(audiobook_id) do
    {:ok, state} = Library.chapter_write_state(audiobook_id)
    state
  end
end
