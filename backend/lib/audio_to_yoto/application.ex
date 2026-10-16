defmodule AudioToYoto.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      AudioToYotoWeb.Telemetry,
      AudioToYoto.Repo,
      {DNSCluster, query: Application.get_env(:audio_to_yoto, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: AudioToYoto.PubSub},
      # Start a worker by calling: AudioToYoto.Worker.start_link(arg)
      # {AudioToYoto.Worker, arg},
      # Start to serve requests, typically the last entry
      AudioToYotoWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: AudioToYoto.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    AudioToYotoWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
