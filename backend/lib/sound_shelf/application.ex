defmodule SoundShelf.Application do
  @moduledoc """
  Starts SoundShelf's supervision tree and applies endpoint configuration changes.

  Upload staging is provisioned and import-job telemetry is attached before
  supervised services begin accepting work.
  """

  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  use Application

  @start_test_tmp Application.compile_env(:sound_shelf, :start_test_tmp, false)

  @doc "Provisions private upload staging and starts the application's supervised services."
  @impl Application
  def start(_type, _args) do
    # The temporary files of an upload are private media, so their
    # directory is provisioned and checked before the server accepts a
    # request.
    :ok = SoundShelf.UploadTempDir.provision!()

    # The import job adapter is attached before the queue starts, so the first
    # recorded failure already has its persisted outcome. The settlement
    # listeners are attached with it, so the first settled chapter or delivery
    # job already has its post-settlement announcement.
    :ok = SoundShelf.Library.ImportJobEvents.attach()
    :ok = SoundShelf.Library.ChapterWriteJobEvents.attach()
    :ok = SoundShelf.Yoto.DeliveryJobEvents.attach()

    test_children =
      if @start_test_tmp do
        [{SoundShelf.TestTmp, name: SoundShelf.TestTmp}]
      else
        []
      end

    children =
      test_children ++
        [
          SoundShelfWeb.Telemetry,
          SoundShelf.Yoto.Vault,
          SoundShelf.Yoto.OAuthAttempts,
          {Task.Supervisor, name: SoundShelf.TaskSupervisor},
          SoundShelf.Repo,
          # PubSub starts before the queue: a job may settle as soon as Oban
          # starts, and its settlement announcement needs the registry.
          {Phoenix.PubSub, name: SoundShelf.PubSub},
          # The live import progress starts before the queue: a job may
          # report as soon as Oban starts executing it. Its snapshots are
          # ephemeral, so a restart loses nothing durable.
          SoundShelf.Library.ImportProgress,
          # Oban needs the repo, so it starts after it. The queue, engine and rescue settings come
          # from the application environment.
          {Oban, Application.fetch_env!(:sound_shelf, Oban)},
          {DNSCluster, query: Application.get_env(:sound_shelf, :dns_cluster_query) || :ignore},
          # Start a worker by calling: SoundShelf.Worker.start_link(arg)
          # {SoundShelf.Worker, arg},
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
  @doc "Applies changed and removed application settings to the Phoenix endpoint."
  @impl Application
  def config_change(changed, _new, removed) do
    SoundShelfWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
