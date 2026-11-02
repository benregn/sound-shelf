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

  The page reads the backend again only when the library announces a
  change of this audiobook. The announcements are refresh hints and they
  are lossy: a hint that never reaches the page is not reconciled by
  polling, and no delivery is guaranteed. A later announcement, a
  reconnect or a reload of the page reads the backend again, and the page
  says that to the reader instead of promising an automatic re-read.

  A page that is opened again rebuilds itself from the backend, so a
  reopened page never shows a remembered state.

  The audio error is the bounded message of the domain's execution status.
  Recorded error text and file references are never rendered.

  A read that fails does not leave the last known status on the page as if
  it were the current one. The page then says with fixed wording that the
  status is unavailable and asks for a reload. It does not claim that the
  import stopped and it does not change the state of the audiobook; a
  later announcement may clear the notice, but the page never promises
  that. A record whose status is unknown never claims that a diagnostic
  is missing.

  The artwork warning is kept apart from the audio state. A missing cover
  never calls the audio a failure, never hides the download of a ready
  audiobook and never offers a retry of the audio.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelf.Library.Notifications
  alias SoundShelfWeb.AudiobookComponents

  @impl Phoenix.LiveView
  def mount(%{"id" => id}, _session, socket) do
    # The page listens to the topic of its own audiobook before it reads
    # the backend, so a change that happens between the read and the
    # subscription cannot be missed.
    if connected?(socket) do
      Notifications.subscribe_audiobook(id)
    end

    case Library.get_audiobook(id) do
      {:ok, audiobook} ->
        socket =
          socket
          |> assign(:page_title, audiobook.title)
          |> assign(:audiobook, audiobook)
          |> assign(:retrying, false)
          |> assign(:retry_message, nil)
          |> read_status(audiobook.id)

        {:ok, socket}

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
  def handle_event("retry", _params, socket) do
    cond do
      # A retry that is already pending is never started a second time.
      socket.assigns.retrying ->
        {:noreply, socket}

      # Only a failed audiobook is retried. The record the page holds can
      # be behind, so the page reads the backend again before it refuses
      # and shows the state it finds.
      socket.assigns.audiobook.state != :failed ->
        {:noreply, refresh(socket)}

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
  def handle_info(:retry, socket) do
    {:noreply, perform_retry(socket)}
  end

  @impl Phoenix.LiveView
  def handle_info(
        %Phoenix.Socket.Broadcast{topic: topic, payload: %{audiobook_id: audiobook_id}},
        socket
      ) do
    if topic == Notifications.audiobook_topic(socket.assigns.audiobook.id) and
         audiobook_id == socket.assigns.audiobook.id do
      # The library announced a change of this audiobook. The page reads
      # the backend again: the read is the only truth the page shows.
      {:noreply, refresh(socket)}
    else
      # A change of another audiobook is not this page's business.
      {:noreply, socket}
    end
  end

  # Every other message is not the page's business.
  def handle_info(_message, socket), do: {:noreply, socket}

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

      {:error, _error} ->
        unavailable(socket)
    end
  end

  # The live status of the audiobook and the indication that it could not be
  # read. A status that cannot be read is never reported as a stopped
  # import: the page says that the status is unavailable and asks for a
  # reload.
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

      <div id="import-status" role="status" aria-live="polite" class="min-w-0">
        <div :if={@status_unavailable} class="text-sm text-base-content/70">
          <p class="font-medium">Status unavailable</p>
          <p>The import status could not be read just now. Reload the page to try again.</p>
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
        This page updates when the import changes. If it looks out of date, reload the page.
      </p>

      <p
        :if={present?(@audiobook.cover_path)}
        id="supplied-cover-availability"
        class="text-sm text-base-content/70"
      >
        A supplied cover image is saved with this audiobook.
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

  defp present?(value), do: not blank?(value)

  defp blank?(nil), do: true
  defp blank?(text) when is_binary(text), do: String.trim(text) == ""
end
