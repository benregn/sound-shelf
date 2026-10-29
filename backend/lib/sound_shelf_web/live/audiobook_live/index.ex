defmodule SoundShelfWeb.AudiobookLive.Index do
  @moduledoc """
  The saved-state library list.

  Cinder owns reading, pagination and URL state for the collection through
  the resource's bounded `:list` action. This LiveView only provides the page
  around it and the slots that present each saved record.
  """

  use SoundShelfWeb, :live_view
  use Cinder.UrlSync

  alias SoundShelfWeb.AudiobookComponents

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <h1 class="text-xl font-semibold">Audiobooks</h1>
      <p class="text-sm text-base-content/70">
        This page shows the state saved on the server. Reopen or reload it to see newer changes.
      </p>

      <Cinder.collection
        resource={SoundShelf.Library.Audiobook}
        action={:list}
        layout={:list}
        page_size={20}
        pagination={[mode: :offset, count: false]}
        initial_load={:sync}
        theme="daisy_ui"
        query_opts={[select: [:title, :author, :state]]}
        url_state={@url_state}
        id="audiobooks"
      >
        <:item :let={audiobook}>
          <div class="min-w-0">
            <h2 class="text-base font-semibold break-words">{audiobook.title}</h2>
            <p class="text-sm break-words text-base-content/70">{audiobook.author}</p>
            <AudiobookComponents.saved_state state={audiobook.state} />
          </div>
        </:item>

        <:empty>
          <p :if={@url_state.current_page == 1}>No audiobooks yet.</p>
          <div :if={@url_state.current_page > 1}>
            <p>No audiobooks are on this page.</p>
            <a href={~p"/audiobooks"} class="link">First page</a>
          </div>
        </:empty>

        <:error>
          <p>The saved library could not be read.</p>
          <p>Reload to try again.</p>
        </:error>
      </Cinder.collection>
    </Layouts.app>
    """
  end
end
