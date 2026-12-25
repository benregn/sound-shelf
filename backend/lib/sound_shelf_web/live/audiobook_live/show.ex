defmodule SoundShelfWeb.AudiobookLive.Show do
  @moduledoc """
  One audiobook's metadata and its live import status.

  The page shows the approved metadata of one audiobook, the live status of
  its import and the controls the state allows: a download for a ready
  audiobook and a retry for a failed one.

  The library announces every update of an audiobook on the topic of that
  audiobook. The connected page listens to that topic only, and it reads
  the audiobook and its execution status again whenever the library
  announces a change. The announcement is a hint and never a truth: the
  page reads the backend, and the read is the only truth it shows. The
  page never renders an announced payload, a file reference or a
  diagnostic.

  The page subscribes before it reads, so a change that happens between
  the read and the subscription cannot be missed.

  While the audiobook is processing, the connected page re-reads the
  audiobook and its execution status every two seconds as well, so the
  page follows the import even when no announcement reaches it. A ready or
  a failed audiobook stops that reconciliation. The pending poll is
  tracked, so exactly one chain of polls exists.

  An announcement whose read fails arms a bounded recovery: the page reads
  again a few times, because the backend may have started a new import
  that the failed read could not see. A successful read ends the
  recovery, and the subscription stays.

  A page that is opened again rebuilds itself from the backend, so a
  reopened page never shows a remembered state.

  The audio error is the bounded message of the domain's execution status.
  Recorded error text and file references are never rendered.

  A read that fails does not leave the last known status on the page as if
  it were the current one. The page then says with fixed wording that the
  status is unavailable. It does not claim that the import stopped and it
  does not change the state of the audiobook; a later successful read
  clears the notice. The page promises a re-read only where it really
  polls, and a record whose status is unknown never claims that a
  diagnostic is missing.

  The artwork warning is kept apart from the audio state. A missing cover
  never calls the audio a failure, never hides the download of a ready
  audiobook and never offers a retry of the audio.

  A saved supplied cover is shown with the metadata. Its image is the
  ID-only same-origin cover route, never the recorded cover URL and never
  a storage path. A cover whose request fails is replaced by a neutral
  accessible fallback, and an audiobook without a cover gets the same
  neutral presentation. Cover availability is independent of the audio
  state: a saved cover shows for a processing, a ready and a failed
  audiobook alike.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AppendStatus
  alias SoundShelf.Yoto.AppendTargets
  alias SoundShelf.Yoto.RuntimeReadiness
  alias SoundShelfWeb.AudiobookComponents
  alias SoundShelfWeb.AudiobookLive.YotoPanel
  alias SoundShelfWeb.Endpoint

  # The interval of the live status.
  @poll_interval 2_000

  # The number of recovery reads after an announcement whose read failed.
  @recovery_reads 3

  @impl Phoenix.LiveView
  def mount(%{"id" => id}, _session, socket) do
    # The page listens to the topic of its own audiobook before it reads
    # the backend, so a change that happens between the read and the
    # subscription cannot be missed.
    #
    # The topic is named by the resource's own action, so the page and the
    # announcement always name the same topic. An id that names no
    # audiobook is not subscribed: the naming action refuses it and the
    # read below answers with the not-found response.
    if connected?(socket) do
      case Library.audiobook_topic(id) do
        {:ok, topic} -> Endpoint.subscribe(topic)
        {:error, _error} -> :ok
      end
    end

    audiobook = SoundShelfWeb.AudiobookLive.get_or_not_found!(id)

    # Subscribe before the first delivery read. A commit that happens
    # before the subscription is still seen by that read, and a later
    # commit reaches the page through the ID-only announcement.
    if connected?(socket) do
      audiobook.id |> Yoto.delivery_topic!() |> Endpoint.subscribe()
      audiobook.id |> Yoto.append_topic!() |> Endpoint.subscribe()
    end

    socket =
      socket
      |> assign(:page_title, audiobook.title)
      |> assign(:audiobook, audiobook)
      |> assign(:retrying, false)
      |> assign(:retry_message, nil)
      |> assign(:sending, false)
      |> assign(:send_message, nil)
      |> assign(:send_availability, :unavailable)
      |> assign(:send_availability_key, nil)
      |> assign(:marked_chapters_available, false)
      |> assign(:marked_append_available, false)
      |> assign(:append_availability, :unavailable)
      |> assign(:append_availability_key, nil)
      |> assign(:retrying_delivery, false)
      |> assign(:delivery_retry_message, nil)
      |> assign(:poll_timer, nil)
      |> assign(:recovery_reads, 0)
      |> assign_append_state()
      |> read_status(audiobook.id)
      |> read_marked_chapters(audiobook.id)
      |> read_delivery(audiobook.id)
      |> read_appends(audiobook.id)

    {:ok, schedule_poll(socket)}
  end

  @impl Phoenix.LiveView
  def handle_event("send_to_yoto", params, socket) do
    socket = read_marked_chapters(socket, socket.assigns.audiobook.id)
    segmentation = segmentation_param(params)

    clickable? =
      case segmentation do
        :marked_chapters -> marked_send_clickable?(socket.assigns)
        :whole_book -> send_clickable?(socket.assigns)
        :invalid_segmentation -> false
      end

    cond do
      segmentation == :invalid_segmentation ->
        {:noreply, assign(socket, :send_message, "The audiobook could not be sent. Please try again.")}

      socket.assigns.sending ->
        {:noreply, socket}

      not clickable? ->
        {:noreply, refresh_send_availability(socket)}

      true ->
        socket =
          socket
          |> assign(:sending, true)
          |> assign(:send_message, nil)

        send(self(), {:send_to_yoto, segmentation})
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("retry_yoto_delivery", _params, socket) do
    cond do
      # A delivery retry that is already pending is never started again.
      socket.assigns.retrying_delivery ->
        {:noreply, socket}

      # Only a fresh ordinary retry candidate is retried. The record the
      # page holds can be behind, so a stale activation only reads the
      # backend again.
      not delivery_retry_clickable?(socket.assigns) ->
        {:noreply, read_delivery(socket, socket.assigns.audiobook.id)}

      true ->
        socket =
          socket
          |> assign(:retrying_delivery, true)
          |> assign(:delivery_retry_message, nil)

        # The retry runs after the page answered the click, so the button
        # can show that a retry is pending.
        send(self(), :retry_yoto_delivery)

        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("open_append_picker", _params, socket) do
    socket =
      socket
      |> read_marked_chapters(socket.assigns.audiobook.id)
      |> refresh_append_availability(true)

    cond do
      socket.assigns.append_picker != :closed ->
        {:noreply, socket}

      not append_clickable?(socket.assigns) ->
        {:noreply, socket}

      true ->
        socket =
          socket
          |> assign(:append_picker, :loading)
          |> assign(:append_message, nil)

        send(self(), :load_append_targets)
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("close_append_picker", _params, socket) do
    {:noreply, close_append_picker(socket)}
  end

  @impl Phoenix.LiveView
  def handle_event("choose_append_target", %{"card-id" => card_id, "title" => title}, socket) do
    if socket.assigns.append_picker == :open and is_binary(card_id) and is_binary(title) do
      {:noreply, assign(socket, :append_confirm, %{card_id: card_id, title: title})}
    else
      {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("cancel_append_target", _params, socket) do
    {:noreply, assign(socket, :append_confirm, nil)}
  end

  @impl Phoenix.LiveView
  def handle_event("confirm_append", params, socket) do
    socket = read_marked_chapters(socket, socket.assigns.audiobook.id)
    segmentation = segmentation_param(params)

    cond do
      segmentation == :invalid_segmentation ->
        {:noreply, assign(socket, :append_message, "The addition was not accepted.")}

      socket.assigns.append_in_flight ->
        {:noreply, socket}

      socket.assigns.append_confirm == nil ->
        {:noreply, socket}

      true ->
        socket = assign(socket, :append_in_flight, true)
        send(self(), {:perform_append, segmentation})
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_event("retry", _params, socket) do
    cond do
      # A retry that is already pending is never started a second time.
      socket.assigns.retrying ->
        {:noreply, socket}

      # Only a failed audiobook is retried. The record the page holds can
      # be behind, so the page reads the backend again before it refuses
      # and follows the import it finds.
      socket.assigns.audiobook.state != :failed ->
        {:noreply, socket |> refresh() |> schedule_poll()}

      true ->
        socket =
          socket
          |> assign(:retrying, true)
          |> assign(:retry_message, nil)

        # The retry runs after the page answered the click, so the button
        # can show that a retry is pending.
        send(self(), :retry)

        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:send_to_yoto, socket) do
    {:noreply, perform_send(socket, :whole_book)}
  end

  def handle_info({:send_to_yoto, segmentation}, socket) do
    {:noreply, perform_send(socket, segmentation)}
  end

  @impl Phoenix.LiveView
  def handle_info(:retry, socket) do
    {:noreply, perform_retry(socket)}
  end

  @impl Phoenix.LiveView
  def handle_info(:retry_yoto_delivery, socket) do
    {:noreply, perform_delivery_retry(socket)}
  end

  @impl Phoenix.LiveView
  def handle_info(:load_append_targets, socket) do
    socket =
      case AppendTargets.list() do
        {:ok, targets} ->
          socket
          |> assign(:append_picker, :open)
          |> assign(:append_targets, targets)

        {:error, reason} ->
          socket
          |> assign(:append_picker, :error)
          |> assign(:append_targets_error, reason)
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info(:perform_append, socket) do
    {:noreply, perform_append(socket, :whole_book)}
  end

  def handle_info({:perform_append, segmentation}, socket) do
    {:noreply, perform_append(socket, segmentation)}
  end

  @impl Phoenix.LiveView
  def handle_info(
        %Phoenix.Socket.Broadcast{topic: topic, payload: %{audiobook_id: audiobook_id}},
        socket
      ) do
    if topic == Library.audiobook_topic!(socket.assigns.audiobook.id) and
         audiobook_id == socket.assigns.audiobook.id do
      # The library announced a change of this audiobook. The page reads
      # the backend again: the read is the only truth the page shows.
      {:noreply, reconcile(socket)}
    else
      # A change of another audiobook is not this page's business.
      {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:yoto_delivery_changed, audiobook_id}, socket) do
    if audiobook_id == socket.assigns.audiobook.id do
      {:noreply, read_delivery(socket, audiobook_id)}
    else
      {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:yoto_append_changed, audiobook_id}, socket) do
    if audiobook_id == socket.assigns.audiobook.id do
      {:noreply, read_appends(socket, audiobook_id)}
    else
      {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def handle_info({:poll, token}, socket) do
    if polling?(socket, token) do
      # The timer was consumed, so the next poll is scheduled again.
      socket =
        socket
        |> assign(:poll_timer, nil)
        |> poll_read()
        |> schedule_poll()

      {:noreply, socket}
    else
      # A timer that was cancelled in the meantime never starts a chain.
      {:noreply, socket}
    end
  end

  # Every other message is not the page's business.
  def handle_info(_message, socket), do: {:noreply, socket}

  # An announcement says that the audiobook changed. The page reads the
  # backend again, and the read is the only truth the page shows.
  #
  # A read that fails arms a bounded recovery: the backend may have
  # started a new import that the failed read could not see, so the page
  # reads again a few times. A successful read ends the recovery.
  defp reconcile(socket) do
    socket = refresh(socket)

    if socket.assigns.status_unavailable do
      socket
      |> assign(:recovery_reads, @recovery_reads)
      |> schedule_poll()
    else
      socket
      |> assign(:recovery_reads, 0)
      |> schedule_poll()
    end
  end

  # The poll reads the backend again. A read that fails spends one of the
  # bounded recovery reads; the last one ends the recovery. A read that
  # succeeds ends it as well.
  defp poll_read(socket) do
    socket = refresh(socket)

    if socket.assigns.status_unavailable do
      assign(socket, :recovery_reads, max(socket.assigns.recovery_reads - 1, 0))
    else
      assign(socket, :recovery_reads, 0)
    end
  end

  # The click starts only the domain acceptance. The acceptance action
  # performs the authoritative master and duplicate checks; the page does
  # not probe the file a second time before calling it.
  defp perform_send(socket, segmentation) do
    audiobook_id = socket.assigns.audiobook.id
    socket = load_delivery(socket, audiobook_id)

    socket =
      cond do
        socket.assigns.delivery_unavailable ->
          assign(socket, :send_message, "The Yoto delivery status could not be read.")

        socket.assigns.delivery != nil ->
          assign(socket, :send_message, nil)

        true ->
          case connection_state() do
            :ok ->
              accept_send(socket, audiobook_id, segmentation)

            {:error, reason} ->
              socket
              |> assign(:send_availability, reason)
              |> assign(:send_message, YotoPanel.connection_message(reason))
          end
      end

    assign(socket, :sending, false)
  end

  defp accept_send(socket, audiobook_id, segmentation) do
    case Yoto.accept_delivery(audiobook_id, %{segmentation: segmentation}) do
      {:ok, _delivery} ->
        socket
        |> read_delivery(audiobook_id)
        |> assign(:send_availability, :existing_delivery)
        |> assign(:send_message, nil)

      {:error, error} ->
        code = YotoPanel.refusal_code(error)
        socket = read_delivery(socket, audiobook_id)

        message =
          if socket.assigns.delivery_unavailable do
            "The Yoto delivery status could not be read."
          else
            YotoPanel.send_refusal_message(code)
          end

        socket
        |> assign(
          :send_availability,
          YotoPanel.refusal_availability(code, socket.assigns.send_availability)
        )
        |> assign(:send_message, message)
    end
  end

  # Reads the durable delivery state and recomputes the advisory Send state
  # from that truth. A failed read clears the last delivery instead of
  # presenting it as current.
  defp read_delivery(socket, audiobook_id) do
    socket
    |> load_delivery(audiobook_id)
    |> refresh_send_availability()
  end

  # ---- Append ----

  # The closed, idle append state of a freshly mounted page.
  defp assign_append_state(socket) do
    socket
    |> assign(:appends, [])
    |> assign(:appends_unavailable, false)
    |> assign(:append_picker, :closed)
    |> assign(:append_targets, [])
    |> assign(:append_targets_error, nil)
    |> assign(:append_confirm, nil)
    |> assign(:append_in_flight, false)
    |> assign(:append_message, nil)
  end

  # Reads the persisted appends of this book. The read is the only truth
  # the page shows: a failed read clears the list instead of presenting
  # the last rows as current.
  defp read_appends(socket, audiobook_id) do
    case Yoto.appends_for_audiobook(audiobook_id) do
      {:ok, appends} ->
        rows =
          Enum.map(appends, fn append ->
            %{append: append, facts: AppendStatus.facts(append)}
          end)

        socket
        |> assign(:appends, rows)
        |> assign(:appends_unavailable, false)

      {:error, _error} ->
        socket
        |> assign(:appends, [])
        |> assign(:appends_unavailable, true)
    end
  end

  defp close_append_picker(socket) do
    socket
    |> assign(:append_picker, :closed)
    |> assign(:append_targets, [])
    |> assign(:append_targets_error, nil)
    |> assign(:append_confirm, nil)
  end

  # The click starts only the domain acceptance. The acceptance action
  # performs the authoritative master, target and duplicate checks; the
  # picker choice is advisory input, and the submitted target ID is
  # revalidated server-side.
  defp perform_append(socket, segmentation) do
    audiobook_id = socket.assigns.audiobook.id
    confirm = socket.assigns.append_confirm

    socket =
      case Yoto.accept_append(audiobook_id, confirm.card_id, %{segmentation: segmentation}) do
        {:ok, _append} ->
          socket
          |> close_append_picker()
          |> assign(:append_message, nil)
          |> read_appends(audiobook_id)

        {:error, error} ->
          socket
          |> assign(:append_confirm, nil)
          |> assign(:append_message, YotoPanel.append_refusal_message(error))
          |> read_appends(audiobook_id)
      end

    assign(socket, :append_in_flight, false)
  end

  # The delivery controls projection is read fresh every time: the active
  # job decision is never cached against the delivery row's own update key,
  # because a job can settle without writing the row. A failed read exposes
  # no actionable control: no delivery row, no job activity and no retry
  # availability is presented as current.
  defp load_delivery(socket, audiobook_id) do
    case Yoto.delivery_controls(audiobook_id) do
      {:ok, controls} ->
        socket
        |> assign(:delivery, controls.delivery)
        |> assign(:delivery_unavailable, false)
        |> assign(:delivery_job_active, controls.job_active)
        |> assign(:delivery_retry, controls.retry)
        |> assign(
          :delivery_presentation,
          YotoPanel.presentation(controls.delivery, controls.job_active)
        )

      {:error, _error} ->
        socket
        |> assign(:delivery, nil)
        |> assign(:delivery_unavailable, true)
        |> assign(:delivery_job_active, nil)
        |> assign(:delivery_retry, nil)
        |> assign(:delivery_presentation, :none)
    end
  end

  # The click starts only the domain retry. The retry action performs the
  # authoritative state, media and connection checks; the page reads the
  # backend again and invokes it only for the fresh ordinary retry
  # candidate, never falling back to a new acceptance.
  defp perform_delivery_retry(socket) do
    audiobook_id = socket.assigns.audiobook.id
    socket = read_delivery(socket, audiobook_id)

    socket =
      if delivery_retry_clickable?(socket.assigns) do
        case Yoto.retry_delivery(socket.assigns.delivery) do
          {:ok, _retried} ->
            # The retry committed: the durable pending state renders with a
            # disabled Send and no clickable Retry, and the resource's
            # notifier announces other tabs after the commit.
            socket
            |> read_delivery(audiobook_id)
            |> assign(:delivery_retry_message, nil)

          {:error, error} ->
            socket = read_delivery(socket, audiobook_id)
            assign(socket, :delivery_retry_message, YotoPanel.retry_refusal_message(error))
        end
      else
        # Another caller may have won in the meantime; the fresh read
        # already corrected the page.
        socket
      end

    assign(socket, :retrying_delivery, false)
  end

  defp delivery_retry_clickable?(assigns) do
    not assigns.delivery_unavailable and assigns.delivery_retry == :available and
      match?(%{status: :failed}, assigns.delivery)
  end

  # Connection and vault checks are metadata-only. No credential is fetched
  # or decrypted here, and no provider call is made from the web layer.
  defp refresh_send_availability(socket) do
    connection = connection_state()
    socket = refresh_append_availability(socket)

    key = {
      socket.assigns.audiobook.id,
      socket.assigns.audiobook.state,
      delivery_key(socket.assigns.delivery),
      socket.assigns.delivery_unavailable,
      connection
    }

    if key == socket.assigns[:send_availability_key] do
      socket
    else
      socket
      |> assign(:send_availability, compute_send_availability(socket, connection))
      |> assign(:send_availability_key, key)
    end
  end

  # The append control uses the same owned-master eligibility as Send, but
  # an existing delivery is irrelevant and the stored connection must also
  # carry the content-view grant needed by target reads. The result is only
  # advisory gating: acceptance remains the authoritative validation.
  defp refresh_append_availability(socket, force \\ false) do
    connection = RuntimeReadiness.append_readiness()

    key = {
      socket.assigns.audiobook.id,
      socket.assigns.audiobook.state,
      socket.assigns.marked_chapters_available,
      connection
    }

    marked_available =
      connection == :ok and socket.assigns.audiobook.state == :ready and
        socket.assigns.marked_chapters_available

    socket = assign(socket, :marked_append_available, marked_available)

    if not force and key == socket.assigns[:append_availability_key] do
      socket
    else
      socket
      |> assign(:append_availability, compute_append_availability(socket, connection))
      |> assign(:append_availability_key, key)
    end
  end

  defp compute_append_availability(socket, connection) do
    cond do
      socket.assigns.audiobook.state != :ready ->
        :not_ready

      connection != :ok ->
        elem(connection, 1)

      true ->
        eligibility_state(socket.assigns.audiobook.id)
    end
  end

  defp append_clickable?(assigns) do
    assigns.audiobook.state == :ready and
      (assigns.append_availability == :eligible or marked_append_clickable?(assigns))
  end

  defp marked_append_clickable?(assigns) do
    assigns.marked_chapters_available and RuntimeReadiness.append_readiness() == :ok
  end

  defp marked_send_clickable?(assigns) do
    assigns.marked_chapters_available and is_nil(assigns.delivery) and
      not assigns.delivery_unavailable and assigns.audiobook.state == :ready and
      RuntimeReadiness.connection() == :ok
  end

  # Only the exact browser value is accepted as marked input. A missing
  # value remains the unchanged whole-book/default path, while a forged
  # value is rejected rather than becoming an alias for either mode.
  defp segmentation_param(%{"segmentation" => "marked_chapters"}), do: :marked_chapters
  defp segmentation_param(%{"segmentation" => _forged}), do: :invalid_segmentation
  defp segmentation_param(_params), do: :whole_book

  defp compute_send_availability(socket, connection) do
    cond do
      socket.assigns.delivery_unavailable ->
        :delivery_unavailable

      socket.assigns.delivery != nil ->
        :existing_delivery

      socket.assigns.audiobook.state != :ready ->
        :not_ready

      connection != :ok ->
        elem(connection, 1)

      true ->
        master_eligibility_for_send(socket)
    end
  end

  # The append availability was refreshed first with the stricter append
  # connection. If it reached the master probe, its result is exactly the
  # same advisory answer Send needs; only a connection short-circuit needs
  # a separate probe here. Acceptance remains authoritative when clicked.
  defp master_eligibility_for_send(socket) do
    case socket.assigns.append_availability do
      state when state in [:not_connected, :reconnect_required, :unavailable] ->
        eligibility_state(socket.assigns.audiobook.id)

      state ->
        state
    end
  end

  defp eligibility_state(audiobook_id) do
    case Yoto.delivery_eligibility(audiobook_id) do
      {:ok, reason} when is_atom(reason) -> reason
      {:error, _error} -> :eligibility_unavailable
    end
  end

  # Media-size reasons belong to the whole-book control only. When marked
  # chapters are available their copy is generated per part, so the text
  # must not imply that the marked control shares the whole-master byte gate.
  defp send_availability_text(:too_large, true),
    do: "Whole-book upload accepts audio no larger than 100,000,000 bytes."

  defp send_availability_text(reason, _marked_available),
    do: YotoPanel.availability_reason(reason)

  defp connection_state, do: RuntimeReadiness.connection()

  defp delivery_key(nil), do: :none

  defp delivery_key(delivery) do
    {:delivery, delivery.status, delivery.playlist_id, delivery.failure_code, delivery.updated_at}
  end

  defp send_clickable?(assigns) do
    assigns.send_availability == :eligible and is_nil(assigns.delivery) and
      not assigns.delivery_unavailable
  end

  # The retry is the domain's own action: the page holds no lifecycle of
  # its own. A refusal is reported with fixed text, and the page reads the
  # backend again, so the state it shows is always the state of the
  # audiobook.
  defp perform_retry(socket) do
    result = Library.retry(socket.assigns.audiobook)

    socket =
      case result do
        {:ok, audiobook} ->
          # The record the domain returned is authoritative: the page knows
          # that the import runs, even when the follow-up read fails.
          socket
          |> assign(:audiobook, audiobook)
          |> refresh()

        {:error, _error} ->
          refresh(socket)
      end

    message = refusal(result, socket.assigns.audiobook.state)

    socket
    |> assign(:retrying, false)
    |> assign(:retry_message, message)
    |> schedule_poll()
  end

  # A refusal is explained with fixed text. The raw error never reaches the
  # page.
  defp refusal({:ok, _audiobook}, _state), do: nil

  # The audiobook runs an import again, so another caller started it.
  defp refusal({:error, _error}, :processing),
    do: "An import is already running for this audiobook."

  defp refusal({:error, error}, _state) do
    if conflict?(error) do
      "An import for this audiobook is already active, so it was not started again."
    else
      "The retry was refused. Please try again."
    end
  end

  # The domain refuses a retry that an active import job already owns. The
  # refusal is recognized by its own message, so the page can explain it
  # without echoing any error text.
  defp conflict?(%Ash.Error.Invalid{errors: errors}) when is_list(errors) do
    Enum.any?(errors, fn
      %{message: message} when is_binary(message) ->
        String.contains?(message, "import job for this audiobook is already active")

      _error ->
        false
    end)
  end

  defp conflict?(_error), do: false

  # The audiobook and its execution status are read again. The backend is
  # the only truth the page shows. A read that fails does not leave the last
  # known status on the page as if it were the current one.
  defp refresh(socket) do
    case Library.get_audiobook(socket.assigns.audiobook.id) do
      {:ok, audiobook} ->
        socket
        |> assign(:audiobook, audiobook)
        |> read_status(audiobook.id)
        |> read_marked_chapters(audiobook.id)
        |> refresh_send_availability()

      {:error, _error} ->
        unavailable(socket)
    end
  end

  # Draft marks are the only client-independent signal that the marked
  # choice can be attempted. Acceptance still performs the full authoritative
  # chapter/file validation; this read only decides whether the explicit
  # choice is rendered.
  defp read_marked_chapters(socket, audiobook_id) do
    case Library.list_chapter_marks(audiobook_id) do
      {:ok, marks} -> assign(socket, :marked_chapters_available, marks != [])
      {:error, _error} -> assign(socket, :marked_chapters_available, false)
    end
  end

  # The live status of the audiobook and the indication that it could not be
  # read. A status that cannot be read is never reported as a stopped
  # import: the page says that the status is unavailable and keeps trying.
  defp read_status(socket, audiobook_id) do
    case Library.import_progress(audiobook_id) do
      {:ok, status} ->
        socket |> assign(:status, status) |> assign(:status_unavailable, false)

      {:error, _error} ->
        unavailable(socket)
    end
  end

  # The status is unknown, so the page says so with fixed wording. It does
  # not claim that the import stopped and it does not change the state of
  # the audiobook.
  defp unavailable(socket) do
    socket
    |> assign(:status, nil)
    |> assign(:status_unavailable, true)
  end

  # The page polls while the audiobook is processing, and it reads again
  # while a bounded recovery is pending. The pending timer is tracked, so
  # exactly one chain of polls exists: a second schedule never adds
  # another timer, a terminal audiobook cancels the pending one, and a
  # message of a timer that was cancelled in the meantime never starts a
  # chain.
  defp schedule_poll(socket) do
    cond do
      not processing?(socket) and not recovering?(socket) ->
        cancel_poll(socket)

      not connected?(socket) ->
        cancel_poll(socket)

      socket.assigns[:poll_timer] ->
        socket

      true ->
        token = make_ref()
        timer = Process.send_after(self(), {:poll, token}, @poll_interval)

        assign(socket, :poll_timer, %{token: token, timer: timer})
    end
  end

  # The pending timer is cancelled and forgotten, so a terminal audiobook
  # is not polled any more.
  defp cancel_poll(socket) do
    case socket.assigns[:poll_timer] do
      %{timer: timer} -> Process.cancel_timer(timer)
      _none -> :ok
    end

    assign(socket, :poll_timer, nil)
  end

  # The message of the pending timer of this page.
  defp polling?(%{assigns: %{poll_timer: %{token: token}}}, token), do: true
  defp polling?(_socket, _token), do: false

  defp processing?(%{assigns: %{audiobook: %{state: :processing}}}), do: true
  defp processing?(_socket), do: false

  # A bounded recovery is pending: an announcement could not be read, so
  # the page reads again a few times.
  defp recovering?(%{assigns: %{recovery_reads: reads}}) when is_integer(reads), do: reads > 0
  defp recovering?(_socket), do: false

  # The page reads the status again by itself only while it polls. A page
  # that does not poll must not promise a re-read.
  defp keeps_reading?(poll_timer), do: not is_nil(poll_timer)

  # The notice of a status that could not be read. It promises a re-read
  # only where the page really re-reads.
  defp unavailable_notice(poll_timer) do
    if keeps_reading?(poll_timer) do
      "The import status could not be read just now. This page keeps trying."
    else
      "The import status could not be read just now. Reload the page to try again."
    end
  end

  # The audio error belongs to a failed or a running import. A ready
  # audiobook has no audio error, whatever a caller wrote into its record.
  defp audio_error?(%{state: :ready}, _status), do: false
  defp audio_error?(_audiobook, %{last_error: error}) when is_binary(error), do: true
  defp audio_error?(_audiobook, _status), do: false

  # A failure without a recorded diagnostic says so instead of showing an
  # empty error. A status that could not be read is unknown, not empty: the
  # page says that the status is unavailable instead.
  defp no_audio_error?(%{state: :failed}, %{last_error: error}) when is_binary(error), do: false
  defp no_audio_error?(%{state: :failed}, %{status: _status}), do: true
  defp no_audio_error?(_audiobook, _status), do: false

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p><.link href={~p"/audiobooks"} class="link">Back to library</.link></p>

      <h1 class="text-xl font-semibold break-words">{@audiobook.title}</h1>
      <p class="text-sm text-base-content/70">
        This page shows the live status of this audiobook's import.
      </p>

      <dl class="min-w-0 space-y-2">
        <div>
          <dt class="text-sm font-medium text-base-content/70">Author</dt>
          <dd class="break-words">{@audiobook.author}</dd>
        </div>
        <div :if={present?(@audiobook.series)}>
          <dt class="text-sm font-medium text-base-content/70">Series</dt>
          <dd class="break-words">{@audiobook.series}</dd>
        </div>
        <div :if={present?(@audiobook.source_url)}>
          <dt class="text-sm font-medium text-base-content/70">Source details</dt>
          <dd class="break-words">{@audiobook.source_url}</dd>
        </div>
      </dl>

      <div id="audiobook-cover" class="mt-4 min-w-0">
        <div :if={present?(@audiobook.cover_path)} id="audiobook-cover-frame" phx-hook="CoverImage">
          <img
            id="audiobook-cover-image"
            src={~p"/audiobooks/#{@audiobook.id}/cover"}
            alt={"Cover of #{@audiobook.title} by #{@audiobook.author}"}
            class="h-auto max-h-64 w-auto max-w-full rounded object-contain"
          />
          <p
            id="audiobook-cover-fallback"
            role="status"
            class="text-sm text-base-content/70"
            data-cover-fallback
            hidden
          >
            The saved cover image could not be loaded.
          </p>
        </div>
        <p
          :if={blank?(@audiobook.cover_path)}
          id="audiobook-cover-empty"
          class="text-sm text-base-content/70"
        >
          No cover image is saved for this audiobook.
        </p>
      </div>

      <div id="import-status" role="status" aria-live="polite" class="min-w-0">
        <div :if={@status_unavailable} class="text-sm text-base-content/70">
          <p class="font-medium">Status unavailable</p>
          <p>{unavailable_notice(@poll_timer)}</p>
        </div>
        <AudiobookComponents.live_status
          :if={not @status_unavailable}
          status={@status.status}
          progress={@status.ffmpeg}
        />
        <AudiobookComponents.import_progress
          :if={not @status_unavailable}
          progress={@status}
          acquisition_kind={@audiobook.acquisition_kind}
        />
      </div>

      <p
        :if={@audiobook.state == :processing}
        id="live-refresh-note"
        class="text-sm text-base-content/70"
      >
        This page updates when the import changes, with periodic checks while it is running.
      </p>

      <div :if={present?(@audiobook.cover_error)} id="artwork-warning" class="min-w-0 text-sm">
        <p class="font-medium">Artwork warning</p>
        <p class="break-words text-base-content/70">
          Some artwork could not be applied or preserved. The audio itself is unaffected.
        </p>
      </div>

      <div :if={audio_error?(@audiobook, @status)} id="audio-error" class="min-w-0 text-sm">
        <p class="font-medium">Audio error</p>
        <p class="break-words text-base-content/70">{@status.last_error}</p>
      </div>
      <p :if={no_audio_error?(@audiobook, @status)} class="text-sm text-base-content/70">
        No diagnostic was recorded for this failure.
      </p>

      <section id="yoto-delivery" class="mt-4 min-w-0 space-y-2">
        <h2 class="text-lg font-medium">Yoto</h2>

        <div id="yoto-delivery-status" role="status" aria-live="polite" class="min-w-0 text-sm">
          <p
            :if={@send_message != nil and @delivery == nil and not @delivery_unavailable}
            id="yoto-send-message"
            class="break-words text-base-content/70"
          >
            {@send_message}
          </p>

          <p :if={@delivery_unavailable} class="break-words text-base-content/70">
            The Yoto delivery status could not be read.
          </p>

          <div :if={@delivery_presentation == :accepted}>
            <p class="break-words text-base-content/70">
              This audiobook is being sent to Yoto. You can leave this page.
            </p>
          </div>

          <div :if={@delivery_presentation == :failed}>
            <p class="break-words font-medium">The audiobook could not be sent to Yoto.</p>
            <p class="break-words text-base-content/70">
              {YotoPanel.failure_message(@delivery)}
            </p>
            <.link
              :if={YotoPanel.failure_settings_link?(@delivery, @delivery_retry)}
              href={~p"/settings/yoto"}
              class="link"
            >
              Open Yoto settings
            </.link>
          </div>

          <div :if={@delivery_presentation == :uncertain}>
            <p class="break-words font-medium">The Yoto delivery outcome is uncertain.</p>
            <p class="break-words text-base-content/70">
              Check the Yoto app.
            </p>
          </div>

          <div :if={@delivery_presentation == :delivered} class="min-w-0">
            <p class="font-medium">Sent to Yoto</p>
            <p class="break-words text-base-content/70">{@delivery.playlist_title}</p>
            <p class="text-base-content/70">
              Playlist ID <span class="break-all font-mono">{@delivery.playlist_id}</span>
            </p>
          </div>

          <p
            :if={is_nil(@delivery) and not is_nil(YotoPanel.availability_reason(@send_availability))}
            class="break-words text-base-content/70"
          >
            {send_availability_text(@send_availability, @marked_chapters_available)}
          </p>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <button
            :if={YotoPanel.show_send_button?(@delivery_presentation)}
            id="send-to-yoto"
            type="button"
            phx-click="send_to_yoto"
            disabled={
              YotoPanel.send_button_disabled?(
                @sending,
                @send_availability,
                @delivery,
                @delivery_unavailable
              )
            }
            class="btn"
          >
            Send to Yoto
          </button>

          <div :if={
            YotoPanel.show_send_button?(@delivery_presentation) and @marked_chapters_available
          }>
            <button
              id="send-marked-to-yoto"
              type="button"
              phx-click="send_to_yoto"
              phx-value-segmentation="marked_chapters"
              disabled={
                @sending or
                  not marked_send_clickable?(%{
                    marked_chapters_available: @marked_chapters_available,
                    delivery: @delivery,
                    delivery_unavailable: @delivery_unavailable,
                    audiobook: @audiobook
                  })
              }
              class="btn"
            >
              Send using marked chapters
            </button>
            <p class="max-w-prose text-xs text-base-content/70">
              Uses your chapter marks. Audio before the first mark becomes an Introduction chapter.
            </p>
          </div>

          <button
            :if={YotoPanel.show_retry_button?(@delivery_presentation, @delivery_retry)}
            id="retry-yoto-delivery"
            type="button"
            phx-click="retry_yoto_delivery"
            disabled={@retrying_delivery}
            class="btn"
          >
            {if is_list(@delivery.marked_positions_ms),
              do: "Retry the marked-chapter delivery",
              else: "Retry the Yoto delivery"}
          </button>

          <.link
            :if={is_nil(@delivery) and YotoPanel.settings_link?(@send_availability)}
            href={~p"/settings/yoto"}
            class="link"
          >
            Open Yoto settings
          </.link>
        </div>

        <p
          :if={@delivery_retry_message}
          id="yoto-retry-message"
          role="alert"
          class="text-sm text-error"
        >
          {@delivery_retry_message}
        </p>

        <div id="yoto-append" class="mt-4 min-w-0 space-y-2">
          <h3 class="text-base font-medium">Add to an existing playlist</h3>

          <div id="yoto-append-list" class="min-w-0 space-y-2">
            <p :if={@appends_unavailable} class="break-words text-sm text-base-content/70">
              The playlist additions could not be read.
            </p>

            <div
              :for={row <- @appends}
              id={"yoto-append-row-#{row.append.id}"}
              class="min-w-0 text-sm"
            >
              <p class="break-words font-medium">{row.append.playlist_title}</p>
              <p class="text-base-content/70">
                Playlist ID <span class="break-all font-mono">{row.append.playlist_id}</span>
              </p>
              <p class="break-words text-base-content/70" role="status">
                {YotoPanel.append_status_text(row.append, row.facts)}
              </p>
            </div>
          </div>

          <.button
            :if={@audiobook.state == :ready and @append_picker == :closed}
            id="open-append-picker"
            type="button"
            phx-click="open_append_picker"
            disabled={@append_availability != :eligible and not @marked_append_available}
            class="btn"
          >
            Add to an existing playlist
          </.button>

          <div
            :if={@append_picker == :loading}
            id="yoto-append-loading"
            class="text-sm text-base-content/70"
          >
            <p>Loading your playlists…</p>
          </div>

          <div :if={@append_picker == :error} id="yoto-append-error" class="min-w-0 text-sm">
            <p class="break-words text-base-content/70">
              {case @append_targets_error do
                :not_connected -> "Connect Yoto before adding to a playlist."
                :reconnect_required -> "Reconnect Yoto before adding to a playlist."
                _other -> "Your playlists could not be loaded."
              end}
            </p>
            <.link
              :if={YotoPanel.append_targets_link?(@append_targets_error)}
              href={~p"/settings/yoto"}
              class="link"
            >
              Open Yoto settings
            </.link>
            <.button type="button" phx-click="close_append_picker" class="btn">
              Close
            </.button>
          </div>

          <div :if={@append_picker == :open} id="yoto-append-picker" class="min-w-0 space-y-2">
            <p :if={@append_confirm == nil} class="text-sm text-base-content/70">
              Choose the playlist to add this audiobook to.
            </p>

            <p
              :if={@append_confirm == nil and @append_targets == []}
              class="text-sm text-base-content/70"
            >
              No owned playlists were found in the connected Yoto account.
            </p>

            <ul :if={@append_confirm == nil} class="space-y-1">
              <li :for={target <- @append_targets} id={"yoto-target-#{target.card_id}"}>
                <.button
                  type="button"
                  phx-click="choose_append_target"
                  phx-value-card-id={target.card_id}
                  phx-value-title={target.title}
                  class="btn btn-sm"
                >
                  {target.title}
                </.button>
                <span class="break-all font-mono text-xs text-base-content/70">{target.card_id}</span>
              </li>
            </ul>

            <div
              :if={@append_confirm != nil}
              id="yoto-append-confirm"
              class="min-w-0 space-y-2 text-sm"
            >
              <p class="break-words">
                Add <span class="font-medium">{@audiobook.title}</span>
                to <span class="font-medium">{@append_confirm.title}</span>
                (playlist ID <span class="break-all font-mono">{@append_confirm.card_id}</span>)?
              </p>
              <p :if={@marked_chapters_available} class="max-w-prose text-xs text-base-content/70">
                Marked chapters use your saved marks; audio before the first mark becomes an Introduction chapter.
              </p>
              <div class="flex flex-wrap items-center gap-2">
                <.button
                  id="confirm-append"
                  type="button"
                  phx-click="confirm_append"
                  disabled={@append_in_flight or @append_availability != :eligible}
                  class="btn btn-primary"
                >
                  Add the whole book
                </.button>
                <.button
                  :if={@marked_chapters_available}
                  id="confirm-append-marked"
                  type="button"
                  phx-click="confirm_append"
                  phx-value-segmentation="marked_chapters"
                  disabled={@append_in_flight or not @marked_append_available}
                  class="btn"
                >
                  Add using marked chapters
                </.button>
                <.button
                  id="cancel-append-target"
                  type="button"
                  phx-click="cancel_append_target"
                  disabled={@append_in_flight}
                  class="btn"
                >
                  Back
                </.button>
              </div>
            </div>

            <.button
              :if={@append_confirm == nil}
              id="close-append-picker"
              type="button"
              phx-click="close_append_picker"
              class="btn"
            >
              Cancel
            </.button>
          </div>

          <p
            :if={@append_message}
            id="yoto-append-message"
            role="alert"
            class="text-sm text-error"
          >
            {@append_message}
          </p>
        </div>
      </section>

      <div class="mt-4 flex flex-wrap items-center gap-2">
        <a
          :if={@audiobook.state == :ready}
          id="download-link"
          href={~p"/audiobooks/#{@audiobook.id}/download"}
          class="btn btn-primary"
        >
          Download the audiobook
        </a>

        <.link
          :if={@audiobook.state == :ready}
          id="chapter-helper-link"
          navigate={~p"/audiobooks/#{@audiobook.id}/chapters"}
          class="btn"
        >
          Chapter helper
        </.link>

        <button
          :if={@audiobook.state == :failed}
          id="retry-button"
          type="button"
          phx-click="retry"
          disabled={@retrying}
          class="btn"
        >
          Retry the import
        </button>
      </div>

      <p :if={@retry_message} id="retry-message" role="alert" class="text-sm text-error">
        {@retry_message}
      </p>
    </Layouts.app>
    """
  end

  defp present?(value), do: not blank?(value)

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
end
