defmodule SoundShelfWeb.YotoLive.Settings do
  use SoundShelfWeb, :live_view

  alias SoundShelf.Yoto

  @impl Phoenix.LiveView
  def mount(_params, session, socket) do
    state = Yoto.settings_status()

    {:ok, assign(socket, state: state, feedback: Map.get(session, "yoto_feedback"))}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <main class="mx-auto max-w-2xl space-y-4 p-4" aria-labelledby="yoto-settings-title">
        <h1 id="yoto-settings-title" class="text-xl font-semibold">Yoto settings</h1>
        <p role="status">
          <%= case @state do %>
            <% :unavailable -> %>
              Yoto connection is unavailable. Configure Yoto to connect.
            <% :disconnected -> %>
              Yoto is disconnected.
            <% :connected -> %>
              Yoto is connected.
            <% :reconnect_required -> %>
              Yoto needs to be reconnected.
          <% end %>
        </p>
        <p :if={@feedback == "connected"} role="status">Yoto connected successfully.</p>
        <p :if={@feedback == "failed"} role="alert">
          Yoto connection was not completed. Please try again.
        </p>
        <p :if={@feedback == "unavailable"} role="alert">Yoto is not configured.</p>
        <.form
          :if={@state != :unavailable}
          for={%{}}
          action={~p"/settings/yoto/connect"}
          method="post"
        >
          <.input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
          <button
            type="submit"
            class="btn btn-primary focus-visible:outline focus-visible:outline-2"
          >
            {if @state == :reconnect_required, do: "Reconnect Yoto", else: "Connect Yoto"}
          </button>
        </.form>
      </main>
    </Layouts.app>
    """
  end
end
