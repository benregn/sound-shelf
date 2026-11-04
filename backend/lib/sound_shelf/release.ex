defmodule SoundShelf.Release do
  @moduledoc """
  Runs the release tasks of a deployed application, without Mix.

  The `migrate` task applies the pending migrations of every repository. The
  start script of the release runs it before the server starts, so a container
  always serves traffic against the schema of its own release.
  """

  @app :sound_shelf

  @doc """
  Applies the pending migrations of every repository of the application.
  """
  def migrate do
    load_app()

    for repo <- repos() do
      {:ok, _result, _apps} =
        Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :up, all: true))
    end
  end

  @doc """
  Rolls one repository back to the given version.
  """
  def rollback(repo, version) do
    load_app()

    {:ok, _result, _apps} =
      Ecto.Migrator.with_repo(repo, &Ecto.Migrator.run(&1, :down, to: version))
  end

  defp repos do
    Application.fetch_env!(@app, :ecto_repos)
  end

  defp load_app do
    # Many platforms require SSL when connecting to the database
    Application.ensure_all_started(:ssl)
    Application.ensure_loaded(@app)
  end
end
