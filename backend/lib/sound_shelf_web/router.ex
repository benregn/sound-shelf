defmodule SoundShelfWeb.Router do
  use SoundShelfWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {SoundShelfWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  # The readiness probe of a deployment. It sits outside the browser
  # pipeline, so it needs no session and no CSRF token.
  scope "/", SoundShelfWeb do
    get "/health", HealthController, :show
  end

  scope "/", SoundShelfWeb do
    pipe_through :browser

    get "/", RootController, :index
    live "/audiobooks", AudiobookLive.Index
    get "/audiobooks/:id/download", AudiobookDownloadController, :download
    get "/audiobooks/:id/cover", AudiobookCoverController, :cover
    live "/audiobooks/:id", AudiobookLive.Show
    live "/imports/new", ImportLive.New

    # The Yoto connection flow. Connect is POST-only so a bare GET can never
    # start an OAuth navigation; the callback is the fixed registered path
    # the operator's client configuration must name verbatim.
    live "/settings/yoto", YotoLive.Settings
    post "/settings/yoto/connect", YotoAuthController, :connect
    get "/settings/yoto/callback", YotoAuthController, :callback
  end

  # The JSON:API boundary sits outside the browser pipeline entirely: no
  # session, no CSRF, no secure-browser headers.
  forward "/api", SoundShelfWeb.JsonApiRouter

  # Enable LiveDashboard and Swoosh mailbox preview in development
  if Application.compile_env(:sound_shelf, :dev_routes) do
    # If you want to use the LiveDashboard in production, you should put
    # it behind authentication and allow only admins to access it.
    # If your application does not have an admins-only section yet,
    # you can use Plug.BasicAuth to set up some basic authentication
    # as long as you are also using SSL (which you should anyway).
    import Phoenix.LiveDashboard.Router

    scope "/dev" do
      pipe_through :browser

      live_dashboard "/dashboard", metrics: SoundShelfWeb.Telemetry
      forward "/mailbox", Plug.Swoosh.MailboxPreview
    end
  end
end
