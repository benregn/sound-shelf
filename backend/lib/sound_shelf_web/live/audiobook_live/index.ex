defmodule SoundShelfWeb.AudiobookLive.Index do
  @moduledoc """
  The saved-state library list.

  Cinder owns reading, pagination and URL state for the collection through
  the resource's bounded `:list` action. This LiveView only provides the page
  around it and the slots that present each saved record.
  """

  use SoundShelfWeb, :live_view

  alias SoundShelfWeb.AudiobookComponents

  @page_title "Audiobooks"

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

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <div class="flex flex-wrap items-center justify-between gap-4">
        <h1 class="text-xl font-semibold">Audiobooks</h1>
        <.link navigate={~p"/imports/new"} class="btn btn-primary btn-sm">Upload an audiobook</.link>
      </div>
      <p class="text-sm text-base-content/70">
        This page shows the state saved on the server. Reopen or reload it to see newer changes.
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
          query_opts={[select: [:id, :title, :author, :state]]}
          url_state={@url_state}
          id="audiobooks"
        >
          <:item :let={audiobook}>
            <div class="min-w-0">
              <h2 class="text-base font-semibold break-words">
                <.link href={~p"/audiobooks/#{audiobook.id}"} class="link">{audiobook.title}</.link>
              </h2>
              <p class="text-sm break-words text-base-content/70">{audiobook.author}</p>
              <AudiobookComponents.saved_state state={audiobook.state} />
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
