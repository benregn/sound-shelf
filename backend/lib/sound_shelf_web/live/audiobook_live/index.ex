defmodule SoundShelfWeb.AudiobookLive.Index do
  @moduledoc """
  The saved-state library list.

  Cinder owns reading, pagination and URL state for the collection through
  the resource's bounded `:list` action. This LiveView only provides the page
  around it and the slots that present each saved record.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelf.Library
  alias SoundShelfWeb.AudiobookComponents
  alias SoundShelfWeb.Endpoint

  @page_title "Audiobooks"
  @refresh_interval 15_000

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket = assign(socket, :refresh_timer, nil)

    if connected?(socket) do
      # The topic is named by the resource's own action, so the page and
      # the announcement always name the same topic.
      Endpoint.subscribe(Library.library_topic!())
      {:ok, schedule_refresh(socket)}
    else
      {:ok, socket}
    end
  end

  # `use Cinder.UrlSync` decodes the raw params in a mount hook that runs
  # before this view's own `handle_params/3`, so structured sort input would
  # reach Cinder's decoder before this view could guard it. Calling the same
  # public functions directly runs both the state decode and the raw
  # parameters handed to the collection through `safe_url_params/1`.
  @impl Phoenix.LiveView
  def handle_params(params, uri, socket) do
    socket = params |> safe_url_params() |> Cinder.UrlSync.handle_params(uri, socket)
    {:noreply, assign(socket, :page_title, @page_title)}
  end

  @impl Phoenix.LiveView
  def handle_info({:table_state_change, _table_id, encoded_state}, socket) do
    {:noreply, Cinder.UrlSync.update_url(socket, encoded_state, get_in(socket.assigns, [:url_state, :uri]))}
  end

  def handle_info(%Phoenix.Socket.Broadcast{topic: topic}, socket) do
    if topic == Library.library_topic!() do
      {:noreply, Cinder.refresh_table(socket, "audiobooks")}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:refresh_library, token}, socket) do
    case socket.assigns.refresh_timer do
      %{token: ^token} ->
        socket = socket |> assign(:refresh_timer, nil) |> refresh_library() |> schedule_refresh()
        {:noreply, socket}

      _stale_timer ->
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveView
  def terminate(_reason, socket) do
    case socket.assigns[:refresh_timer] do
      %{timer: timer} -> Process.cancel_timer(timer)
      _none -> :ok
    end

    :ok
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="flex flex-wrap items-center justify-between gap-4">
        <h1 class="text-xl font-semibold">Audiobooks</h1>
        <.link navigate={~p"/imports/new"} class="btn btn-primary btn-sm">Upload an audiobook</.link>
      </div>
      <p class="text-sm text-base-content/70">
        Current upload status and cover availability update as the library changes and periodically while open.
      </p>

      <nav aria-label="Audiobooks">
        <Cinder.collection
          resource={SoundShelf.Library.Audiobook}
          action={:list}
          layout={:list}
          page_size={20}
          pagination={[mode: :offset, count: false]}
          initial_load={:sync}
          theme="daisy_ui"
          query_opts={[
            select: [:id, :title, :author, :state],
            load: [:library_execution_status, :cover_error, :cover_path]
          ]}
          url_state={@url_state}
          id="audiobooks"
        >
          <:item :let={audiobook}>
            <div class="min-w-0">
              <h2 class="text-base font-semibold break-words">
                <.link href={~p"/audiobooks/#{audiobook.id}"} class="link">{audiobook.title}</.link>
              </h2>
              <p class="text-sm break-words text-base-content/70">{audiobook.author}</p>
              <AudiobookComponents.live_status
                status={audiobook.library_execution_status.status}
                activity={audiobook.library_execution_status.activity}
              />
              <p :if={audiobook.cover_path} class="text-sm text-base-content/70">
                Cover available
              </p>
              <p :if={audiobook.cover_error} class="text-sm text-base-content/70">
                Artwork warning. The audio is unaffected.
              </p>
            </div>
          </:item>

          <:empty>
            <p :if={@url_state.current_page == 1}>No audiobooks yet.</p>
            <div :if={@url_state.current_page > 1}>
              <p>No audiobooks are on this page.</p>
              <.link href={~p"/audiobooks"} class="link">First page</.link>
            </div>
          </:empty>

          <:error>
            <p>The saved library could not be read.</p>
            <p>Reload to try again.</p>
          </:error>
        </Cinder.collection>
      </nav>
    </Layouts.app>
    """
  end

  # The Cinder collection remains the owner of pagination and URL state.
  # The announcement and the single fallback timer ask its documented API
  # to refresh the current page without rebuilding or duplicating its query.
  defp refresh_library(socket), do: Cinder.refresh_table(socket, "audiobooks")

  defp schedule_refresh(%{assigns: %{refresh_timer: nil}} = socket) do
    token = make_ref()
    timer = Process.send_after(self(), {:refresh_library, token}, @refresh_interval)
    assign(socket, :refresh_timer, %{token: token, timer: timer})
  end

  defp schedule_refresh(socket), do: socket

  # Cinder decodes `sort` from the URL as a plain string; Plug parses
  # `?sort[]=title` into a list and `?sort[title]=asc` into a map, so keep
  # only string input and drop anything else.
  defp safe_url_params(params) do
    Map.update(params, "sort", nil, fn
      sort when is_binary(sort) -> sort
      _structured -> nil
    end)
  end
end
