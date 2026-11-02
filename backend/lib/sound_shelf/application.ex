defmodule SoundShelf.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  use Application

  @impl Application
  def start(_type, _args) do
    # The temporary files of an upload are private media, so their
    # directory is provisioned and checked before the server accepts a
    # request.
    :ok = SoundShelf.UploadTempDir.provision!()

    # The import job adapter is attached before the queue starts, so the first
    # recorded failure already has its persisted outcome.
    :ok = SoundShelf.Library.ImportJobEvents.attach()

    # The refresh relay watches the same spans before the queue starts, so
    # the first transition of the first job already announces.
    :ok = SoundShelf.Library.ImportJobRefresh.attach()

    children = [
      SoundShelfWeb.Telemetry,
      SoundShelf.Repo,
      # Oban needs the repo, so it starts after it. The queue, engine and rescue settings come
      # from the application environment.
      {Oban, Application.fetch_env!(:sound_shelf, Oban)},
      {DNSCluster, query: Application.get_env(:sound_shelf, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: SoundShelf.PubSub},
      # The refresh listener needs the Oban notifier it registers on and
      # the PubSub it forwards to, so it starts after both.
      SoundShelf.Library.ImportJobRefresh,
      # Start to serve requests, typically the last entry
      SoundShelfWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: SoundShelf.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl Application
  def config_change(changed, _new, removed) do
    SoundShelfWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
