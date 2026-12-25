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
    <Layouts.app flash={@flash} wide={true}>
      <p><.link href={~p"/audiobooks/#{@audiobook.id}"} class="link">Back to the audiobook</.link></p>

      <h1 class="text-xl font-semibold break-words">Chapter helper</h1>
      <p class="text-sm text-base-content/70 break-words">
        {@audiobook.title} — mark chapter starts by ear. Marks are stored as you make them; nothing is written to the audio file until you choose Save.
      </p>

      <div
        id="chapter-operation-root"
        phx-hook="ChapterPlayer"
        data-book-id={@audiobook.id}
        data-scan-token={@master_identity && @master_identity.token}
        data-scan-cache-eligible={
          if @write_state == :draft and @scan_activity == :idle and is_nil(@scan_result) and
               not is_nil(@master_identity) and is_binary(@master_identity.token) do
            "true"
          else
            "false"
          end
        }
        data-scan-running={if @scan_activity == :running, do: "true", else: "false"}
      >
        <div
          id="chapter-operation-status"
          role="status"
          tabindex="-1"
          class="mt-4 rounded-box border border-base-300 bg-base-200/60 px-3 py-2 text-sm"
        >
          {@operation_status.message}
        </div>

        <div
          :if={@operation_alert}
          id="chapter-operation-failed"
          role="alert"
          class="mt-4 text-sm text-error"
        >
          {@operation_alert}
        </div>

        <div :if={@write_state == :not_ready} id="chapters-ineligible" class="mt-4 text-sm">
          <p class="font-medium">The chapter helper needs a finished audiobook.</p>
          <p class="text-base-content/70">Wait for the import to finish before marking chapters.</p>
        </div>

        <div :if={@write_state == :unavailable} id="chapters-unavailable" class="mt-4 text-sm">
          <p class="font-medium">This audiobook's audio file is not available right now.</p>
          <p class="text-base-content/70">
            The file could not be checked. Any known chapter operation phase remains visible above.
          </p>
        </div>

        <.saved_chapters
          :if={@write_state == :saved}
          file_chapters={@file_chapters}
          restore_state={@restore_state}
          write_error={@write_error}
        />

        <.restoring_chapters
          :if={@write_state == :restoring}
          file_chapters={@file_chapters}
          file_has_chapters={@file_has_chapters}
          write_error={@write_error}
        />

        <.saving_chapters
          :if={@write_state == :saving}
          marks={@marks}
          codec={@codec}
          duration_seconds={@master_duration_seconds}
          write_error={@write_error}
        />

        <.draft_helper
          :if={@write_state == :draft}
          audiobook={@audiobook}
          marks={@marks}
          codec={@codec}
          master_identity={@master_identity}
          scan_activity={@scan_activity}
          scan_result={@scan_result}
          scan_error={@scan_error}
          write_error={@write_error}
          write_notice={@write_notice}
        />
      </div>
    </Layouts.app>
    """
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

  defp draft_helper(assigns) do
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

  defp saved_chapters(assigns) do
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

  defp restoring_chapters(assigns) do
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

  defp saving_chapters(assigns) do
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
  defp format_position_ms(position_ms) do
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
