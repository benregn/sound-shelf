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
  alias SoundShelf.Yoto.RuntimeReadiness
  alias SoundShelfWeb.AudiobookComponents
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

    case Library.get_audiobook(id) do
      {:ok, audiobook} ->
        # Subscribe before the first delivery read. A commit that happens
        # before the subscription is still seen by that read, and a later
        # commit reaches the page through the ID-only announcement.
        if connected?(socket) do
          audiobook.id |> Yoto.delivery_topic() |> Endpoint.subscribe()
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
          |> assign(:retrying_delivery, false)
          |> assign(:delivery_retry_message, nil)
          |> assign(:poll_timer, nil)
          |> assign(:recovery_reads, 0)
          |> read_status(audiobook.id)
          |> read_delivery(audiobook.id)

        {:ok, schedule_poll(socket)}

      {:error, error} ->
        # Only a missing record or an unparseable id is normalized to 404.
        # Other read failures keep their own status instead of looking like
        # a missing record.
        if lookup_failure?(error) do
          raise(Ash.Error.Query.NotFound,
            resource: SoundShelf.Library.Audiobook,
            primary_key: %{id: id}
          )
        else
          raise(error)
        end
    end
  end

  @impl Phoenix.LiveView
  def handle_event("send_to_yoto", _params, socket) do
    cond do
      socket.assigns.sending ->
        {:noreply, socket}

      not send_clickable?(socket.assigns) ->
        {:noreply, refresh_send_availability(socket)}

      true ->
        socket =
          socket
          |> assign(:sending, true)
          |> assign(:send_message, nil)

        send(self(), :send_to_yoto)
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
    {:noreply, perform_send(socket)}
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
  defp perform_send(socket) do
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
              accept_send(socket, audiobook_id)

            {:error, reason} ->
              socket
              |> assign(:send_availability, reason)
              |> assign(:send_message, connection_send_message(reason))
          end
      end

    assign(socket, :sending, false)
  end

  defp accept_send(socket, audiobook_id) do
    case Yoto.accept_delivery(audiobook_id) do
      {:ok, delivery} ->
        :ok = Yoto.notify_delivery_changed(audiobook_id)

        socket
        |> assign(:delivery, delivery)
        |> assign(:delivery_unavailable, false)
        |> assign(:send_availability, :existing_delivery)
        |> assign(:send_message, nil)

      {:error, error} ->
        code = acceptance_code(error)
        socket = read_delivery(socket, audiobook_id)

        message =
          if socket.assigns.delivery_unavailable do
            "The Yoto delivery status could not be read."
          else
            send_refusal_message(code)
          end

        socket
        |> assign(
          :send_availability,
          refusal_availability(code, socket.assigns.send_availability)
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

      {:error, _error} ->
        socket
        |> assign(:delivery, nil)
        |> assign(:delivery_unavailable, true)
        |> assign(:delivery_job_active, nil)
        |> assign(:delivery_retry, nil)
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
          {:ok, retried} ->
            # The acceptance committed: the durable pending state renders
            # with a disabled Send and no clickable Retry, and the other
            # tabs are announced after the commit.
            :ok = Yoto.notify_delivery_changed(retried.audiobook_id)

            socket
            |> read_delivery(audiobook_id)
            |> assign(:delivery_retry_message, nil)

          {:error, error} ->
            socket = read_delivery(socket, audiobook_id)
            assign(socket, :delivery_retry_message, retry_refusal_message(error, socket.assigns))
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

  # A refusal is explained with fixed text. The raw error never reaches the
  # page. A competing acceptance needs no message of its own: the fresh
  # read already shows the delivery the other caller owns.
  defp retry_refusal_message(error, assigns) do
    case acceptance_code(error) do
      code when code in [:not_connected, :reconnect_required] ->
        connection_send_message(code)

      code
      when code in [
             :not_ready,
             :master_unavailable,
             :invalid_media,
             :unknown_duration,
             :too_large,
             :too_long
           ] ->
        "This audiobook cannot be sent to Yoto."

      code when code in [:duplicate, :active_job] ->
        nil

      _unknown ->
        if assigns.delivery_retry == :available do
          nil
        else
          "The retry was not accepted."
        end
    end
  end

  # Connection and vault checks are metadata-only. No credential is fetched
  # or decrypted here, and no provider call is made from the web layer.
  defp refresh_send_availability(socket) do
    connection = connection_state()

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
        # This advisory probe runs at most once for each distinct page input;
        # acceptance remains the authoritative validation when Send is clicked.
        eligibility_state(socket.assigns.audiobook.id)
    end
  end

  defp eligibility_state(audiobook_id) do
    case Yoto.delivery_eligibility(audiobook_id) do
      {:ok, reason} when is_atom(reason) -> reason
      {:error, _error} -> :eligibility_unavailable
    end
  end

  defp connection_state, do: RuntimeReadiness.connection()

  defp delivery_key(nil), do: :none

  defp delivery_key(delivery) do
    {:delivery, delivery.status, delivery.playlist_id, delivery.failure_code, delivery.updated_at}
  end

  defp send_clickable?(assigns) do
    assigns.send_availability == :eligible and is_nil(assigns.delivery) and
      not assigns.delivery_unavailable
  end

  defp acceptance_code(%{errors: errors} = error) when is_list(errors) do
    case direct_acceptance_code(error) do
      nil -> Enum.find_value(errors, &acceptance_code/1)
      code -> code
    end
  end

  defp acceptance_code(error), do: direct_acceptance_code(error)

  defp direct_acceptance_code(%{vars: vars}) when is_list(vars), do: Keyword.get(vars, :code)
  defp direct_acceptance_code(%{vars: vars}) when is_map(vars), do: Map.get(vars, :code)
  defp direct_acceptance_code(_error), do: nil

  defp refusal_availability(code, current) when code in [:duplicate, :active_job], do: current

  defp refusal_availability(code, _current) when code in [:not_connected, :reconnect_required],
    do: code

  defp refusal_availability(code, _current)
       when code in [
              :not_ready,
              :master_unavailable,
              :invalid_media,
              :unknown_duration,
              :too_large,
              :too_long
            ],
       do: code

  defp refusal_availability(_code, current), do: current

  defp connection_send_message(:not_connected), do: "Connect Yoto before sending."
  defp connection_send_message(:reconnect_required), do: "Reconnect Yoto before sending."
  defp connection_send_message(_reason), do: "Yoto sending is unavailable."

  defp send_refusal_message(code) when code in [:duplicate, :active_job],
    do: "This audiobook already has a Yoto delivery."

  defp send_refusal_message(:not_connected), do: "Connect Yoto before sending."

  defp send_refusal_message(:reconnect_required), do: "Reconnect Yoto before sending."

  defp send_refusal_message(code)
       when code in [
              :not_ready,
              :master_unavailable,
              :invalid_media,
              :unknown_duration,
              :too_large,
              :too_long
            ],
       do: "This audiobook cannot be sent to Yoto."

  defp send_refusal_message(_code), do: "The audiobook could not be sent. Please try again."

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
        |> refresh_send_availability()

      {:error, _error} ->
        unavailable(socket)
    end
  end

  # The live status of the audiobook and the indication that it could not be
  # read. A status that cannot be read is never reported as a stopped
  # import: the page says that the status is unavailable and keeps trying.
  defp read_status(socket, audiobook_id) do
    case Library.execution_status(audiobook_id) do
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

  # AshPhoenix maps Ash errors to plug statuses, so a wrapped `NotFound`
  # already classifies itself as 404; only the malformed-id special case
  # still needs matching by hand.
  defp lookup_failure?(error) do
    Plug.Exception.status(error) == 404 or malformed_id?(error)
  end

  # An unparsable id arrives wrapped as `InvalidArgument` on the `:id` field,
  # which AshPhoenix maps to 400; naming no record still answers 404 here.
  defp malformed_id?(%Ash.Error.Invalid{errors: [_first | _rest] = errors}) do
    Enum.all?(errors, &match?(%Ash.Error.Query.InvalidArgument{field: :id}, &1))
  end

  defp malformed_id?(_error), do: false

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
          activity={@status.activity}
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

          <div :if={delivery_accepted?(@delivery, @delivery_job_active)}>
            <p class="break-words text-base-content/70">
              This audiobook is being sent to Yoto. You can leave this page.
            </p>
          </div>

          <div :if={delivery_status?(@delivery, [:failed])}>
            <p class="break-words font-medium">The audiobook could not be sent to Yoto.</p>
            <p class="break-words text-base-content/70">
              {delivery_failure_message(@delivery)}
            </p>
            <.link
              :if={yoto_failure_settings_link?(@delivery, @delivery_retry)}
              href={~p"/settings/yoto"}
              class="link"
            >
              Open Yoto settings
            </.link>
          </div>

          <div :if={delivery_uncertain?(@delivery, @delivery_job_active)}>
            <p class="break-words font-medium">The Yoto delivery outcome is uncertain.</p>
            <p class="break-words text-base-content/70">
              Check the Yoto app.
            </p>
          </div>

          <div :if={delivery_status?(@delivery, [:delivered])} class="min-w-0">
            <p class="font-medium">Sent to Yoto</p>
            <p class="break-words text-base-content/70">{@delivery.playlist_title}</p>
            <p class="text-base-content/70">
              Playlist ID <span class="break-all font-mono">{@delivery.playlist_id}</span>
            </p>
          </div>

          <p
            :if={is_nil(@delivery) and not is_nil(availability_reason(@send_availability))}
            class="break-words text-base-content/70"
          >
            {availability_reason(@send_availability)}
          </p>
        </div>

        <div class="flex flex-wrap items-center gap-2">
          <button
            :if={show_send_button?(@delivery, @delivery_job_active)}
            id="send-to-yoto"
            type="button"
            phx-click="send_to_yoto"
            disabled={
              send_button_disabled?(@sending, @send_availability, @delivery, @delivery_unavailable)
            }
            class="btn"
          >
            Send to Yoto
          </button>

          <button
            :if={show_delivery_retry_button?(@delivery, @delivery_retry)}
            id="retry-yoto-delivery"
            type="button"
            phx-click="retry_yoto_delivery"
            disabled={@retrying_delivery}
            class="btn"
          >
            Retry the Yoto delivery
          </button>

          <.link
            :if={is_nil(@delivery) and yoto_settings_link?(@send_availability)}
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

  defp delivery_status?(nil, _statuses), do: false
  defp delivery_status?(%{status: status}, statuses), do: status in statuses

  # The accepted presentation of a delivery whose request is outstanding:
  # every pending row, and a creating row whose job the queue still owns.
  # A creating row without an active job is uncertain instead.
  defp delivery_accepted?(nil, _job_active), do: false
  defp delivery_accepted?(%{status: :pending}, _job_active), do: true
  defp delivery_accepted?(%{status: :creating}, true), do: true
  defp delivery_accepted?(_delivery, _job_active), do: false

  # The uncertain outcome: every unknown row, and a creating row whose job
  # is observably gone. Neither Send nor Retry is offered for either.
  defp delivery_uncertain?(nil, _job_active), do: false
  defp delivery_uncertain?(%{status: :unknown}, _job_active), do: true
  defp delivery_uncertain?(%{status: :creating}, false), do: true
  defp delivery_uncertain?(_delivery, _job_active), do: false

  # The bounded reason of a failed delivery, keyed by its safe failure
  # code. An absent or unrecognized code falls back to the fixed generic
  # reason; provider text, paths and diagnostics are never rendered.
  defp delivery_failure_message(%{failure_code: :master_unavailable}),
    do: "The master file is missing or unreadable."

  defp delivery_failure_message(%{failure_code: :too_large}),
    do: "Yoto accepts audio no larger than 100,000,000 bytes."

  defp delivery_failure_message(%{failure_code: :reconnect_required}),
    do: "Yoto must be reconnected before the audiobook can be sent."

  defp delivery_failure_message(%{failure_code: :connection_unavailable}),
    do: "The Yoto connection is unavailable."

  defp delivery_failure_message(%{failure_code: :upload_failed}),
    do: "The upload to Yoto failed."

  defp delivery_failure_message(%{failure_code: :transcode_failed}),
    do: "Yoto could not prepare the audio."

  defp delivery_failure_message(%{failure_code: :transcode_timeout}),
    do: "Yoto took too long to prepare the audio."

  defp delivery_failure_message(%{failure_code: :invalid_playlist}),
    do: "The playlist details could not be used."

  defp delivery_failure_message(_delivery),
    do: "The audiobook could not be sent to Yoto."

  # The settings link of a connection failure: the recorded failure is a
  # connection or reconnection one, or the current connection state is
  # what blocks the retry.
  defp yoto_failure_settings_link?(delivery, retry) do
    connection_failure?(delivery) or retry in [:not_connected, :reconnect_required, :unavailable]
  end

  defp connection_failure?(%{failure_code: code}),
    do: code in [:reconnect_required, :connection_unavailable]

  defp connection_failure?(_delivery), do: false

  # The retry control exists only when the domain read permits an ordinary
  # retry of the failed delivery; it is disabled while one click is in
  # flight, and the accepted retry removes it through the persisted state.
  defp show_delivery_retry_button?(%{status: :failed}, :available), do: true
  defp show_delivery_retry_button?(_delivery, _retry), do: false

  defp show_send_button?(nil, _job_active), do: true
  defp show_send_button?(%{status: :pending}, _job_active), do: true
  defp show_send_button?(%{status: :creating}, true), do: true
  defp show_send_button?(_delivery, _job_active), do: false

  defp send_button_disabled?(sending, availability, delivery, delivery_unavailable) do
    sending or delivery_unavailable or availability != :eligible or delivery != nil
  end

  defp availability_reason(:delivery_unavailable),
    do: "The Yoto delivery status could not be read."

  defp availability_reason(:not_ready),
    do: "Send to Yoto is available when the audiobook is ready."

  defp availability_reason(:not_connected), do: "Connect Yoto before sending."

  defp availability_reason(:reconnect_required), do: "Reconnect Yoto before sending."

  defp availability_reason(:too_large), do: "Yoto accepts audio no larger than 100,000,000 bytes."

  defp availability_reason(:too_long), do: "Yoto accepts audio shorter than 60 minutes."

  defp availability_reason(:unavailable), do: "Yoto sending is unavailable."

  defp availability_reason(:eligibility_unavailable), do: "Yoto sending is unavailable."

  defp availability_reason(reason)
       when reason in [:master_unavailable, :invalid_media, :unknown_duration, :not_found],
       do: "This audiobook cannot be sent to Yoto."

  defp availability_reason(_reason), do: nil

  defp yoto_settings_link?(reason),
    do: reason in [:not_connected, :reconnect_required, :unavailable]

  defp present?(value), do: not blank?(value)

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
end
