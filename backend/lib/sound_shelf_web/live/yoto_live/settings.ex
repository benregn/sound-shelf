defmodule SoundShelfWeb.YotoLive.Settings do
  @moduledoc """
  The Yoto connection status of this installation and its Connect action.

  The page answers one question from stored metadata and configuration
  availability — never a live credential check, never a decrypt, never a
  provider call: an access token's expiry is not reconnection, and a row
  whose ciphertext or key is bad still says whatever its persisted flag
  says. Configuration is checked first because nothing can connect without
  it; missing or invalid configuration means **Unavailable**. With valid
  configuration, no row means **Disconnected**, a row flagged for
  reconnection means **Reconnect required**, and an unflagged row means
  **Connected**. A read error means **Unavailable** with generic feedback:
  the operator is told the state cannot be read, not why.

  The action is a normal HTTP form submission — not a LiveView event —
  because the answer to Connect is a browser navigation away from the
  application to the provider's consent page. **Connect Yoto** appears when
  disconnected, **Reconnect Yoto** when the row is flagged, and no action
  when unavailable or connected. The POST is CSRF-protected by the ordinary
  browser pipeline; GET cannot initiate. The flash the callback redirect
  carries is the page's only feedback about an outcome, in the same flash
  treatment as every other page.
  """

  use SoundShelfWeb, :live_view

  import Phoenix.Controller, only: [get_csrf_token: 0]

  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.ConnectFlow

  @page_title "Yoto settings"

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok, assign(socket, page_title: @page_title, status: status())}
  end

  # The same configuration check the connect flow applies: a deployment
  # whose configured callback path disagrees with the routes cannot connect,
  # so the page renders Unavailable rather than an action that always fails.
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
