defmodule SoundShelfWeb.YotoLive.Settings do
  @moduledoc """
  Shows installation-wide Yoto connection status and the Connect/Reconnect form.

  Status uses configuration and stored metadata only: rendering neither decrypts
  credentials nor calls Yoto, and token expiry alone does not require reconnection.
  """

  use SoundShelfWeb, :live_view

  import Phoenix.Controller, only: [get_csrf_token: 0]

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.ConnectFlow

  @page_title "Yoto settings"

  @doc "Loads connection availability and persisted status for this page visit."
  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: @page_title, status: status())}
  end

  defp status do
    case ConnectFlow.configuration(~p"/settings/yoto/callback") do
      {:ok, _configuration} -> connection_state()
      {:error, _reason} -> :unavailable
    end
  end

  defp connection_state do
    case Yoto.connection_status() do
      {:ok, nil} -> :disconnected
      {:ok, %{reconnect_required: true}} -> :reconnect_required
      {:ok, %{reconnect_required: false}} -> :connected
      {:error, _error} -> :unavailable
    end
  end

  @doc "Renders status and a CSRF-protected HTTP form when connection or reconnection is available."
  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <h1 class="text-xl font-semibold">Yoto settings</h1>

      <div class="card border border-base-300 bg-base-100">
        <div class="card-body gap-4">
          <div class="flex flex-wrap items-center justify-between gap-4">
            <div>
              <h2 class="font-semibold">Yoto account</h2>
              <p class="mt-1 text-sm text-base-content/70">
                One Yoto account supplies every playlist delivery of this installation.
              </p>
            </div>
            <p class="flex items-center gap-2 text-sm">
              <span class="text-base-content/70">Status:</span>
              <span class={["badge font-medium", status_badge(@status)]}>{status_text(@status)}</span>
            </p>
          </div>

          <p :if={@status == :unavailable} class="text-sm text-base-content/70">
            The connection cannot be used right now. No action is available.
          </p>

          <form
            :if={@status in [:disconnected, :reconnect_required]}
            action={~p"/settings/yoto/connect"}
            method="post"
            class="mt-1"
          >
            <.input type="hidden" name="_csrf_token" value={get_csrf_token()} />
            <.button
              type="submit"
              class={[
                "btn btn-primary min-h-11 w-full sm:w-auto",
                "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
              ]}
            >
              {action_text(@status)}
            </.button>
          </form>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp status_text(:unavailable), do: "Unavailable"
  defp status_text(:disconnected), do: "Disconnected"
  defp status_text(:reconnect_required), do: "Reconnect required"
  defp status_text(:connected), do: "Connected"

  defp status_badge(:unavailable), do: "badge-neutral"
  defp status_badge(:disconnected), do: "badge-neutral"
  defp status_badge(:reconnect_required), do: "badge-warning"
  defp status_badge(:connected), do: "badge-success"

  defp action_text(:disconnected), do: "Connect Yoto"
  defp action_text(:reconnect_required), do: "Reconnect Yoto"
end
