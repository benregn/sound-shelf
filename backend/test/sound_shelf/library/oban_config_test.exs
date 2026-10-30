defmodule SoundShelf.Library.ObanConfigTest do
  @moduledoc """
  The durable queue foundation is configuration, supervision and a database schema.

  These tests check the configured values, the running supervisor, the created tables and one
  insertion that must stay unexecuted until something explicitly drains it.
  """

  use SoundShelf.DataCase, async: true

  alias SoundShelf.Repo

  defmodule NoMediaWorker do
    @moduledoc """
    A test-only worker that does no media work.

    It only signals the registered receiver, so a test can prove that an inserted job was never
    executed.
    """

    use Oban.Worker, queue: :imports, max_attempts: 3

    @impl Oban.Worker
    def perform(_job) do
      case Process.whereis(:oban_config_test_receiver) do
        nil -> :ok
        receiver -> send(receiver, :executed)
      end
    end
  end

  describe "the configured queue" do
    test "runs a single imports consumer against the application repo" do
      config = Application.get_env(:sound_shelf, Oban)

      assert config[:repo] == SoundShelf.Repo
      assert config[:queues] == [imports: 1]
    end

    test "rescues stuck long jobs after 24 hours through the lifeline service option" do
      config = Application.get_env(:sound_shelf, Oban)

      assert config[:lifeline] == [rescue_after: {24, :hours}]

      normalized = Oban.Config.new(repo: SoundShelf.Repo, lifeline: config[:lifeline])

      assert {Oban.Lifeline, [rescue_after: {24, :hours}]} in normalized.plugins
    end

    test "keeps the ordinary scheduler and adds no other background service" do
      config = Application.get_env(:sound_shelf, Oban)

      refute Keyword.has_key?(config, :crontab)
      refute Keyword.has_key?(config, :plugins)
      refute Keyword.has_key?(config, :cron)
      refute Keyword.has_key?(config, :pruner)
      refute Keyword.has_key?(config, :reindexer)

      normalized = Oban.Config.new(repo: SoundShelf.Repo, queues: config[:queues])

      assert normalized.stager == {Oban.Stager, []}
      assert normalized.plugins == []
    end
  end

  describe "the test instance" do
    test "runs Oban manually so inserted jobs are never picked up" do
      config = Application.get_env(:sound_shelf, Oban)

      assert config[:testing] == :manual
      assert Oban.config().testing == :manual
      assert Oban.config().queues == []
    end
  end

  describe "the supervised instance" do
    test "starts Oban after the repo" do
      assert is_pid(Oban.whereis(Oban))
      assert Oban.config().repo == SoundShelf.Repo

      children = Supervisor.which_children(SoundShelf.Supervisor)

      assert oban_index(children) < repo_index(children)
    end
  end

  describe "the queue tables" do
    test "exist in the database at the migrated Oban version" do
      assert Oban.Migration.migrated_version(repo: Repo) ==
               Oban.Migration.current_version(repo: Repo)

      %{rows: [[table_count]]} =
        Ecto.Adapters.SQL.query!(
          Repo,
          "SELECT count(*) FROM information_schema.tables WHERE table_name = 'oban_jobs'",
          []
        )

      assert table_count == 1
    end
  end

  describe "an inserted job" do
    test "is stored in the imports queue and stays unexecuted" do
      Process.register(self(), :oban_config_test_receiver)

      changeset = NoMediaWorker.new(%{id: 1})

      assert {:ok, job} = Oban.insert(changeset)

      assert job.queue == "imports"
      assert job.state == "available"
      assert job.attempt == 0

      stored = Repo.get(Oban.Job, job.id)

      assert stored.state == "available"
      assert stored.attempt == 0
      assert stored.attempted_at == nil
      assert stored.completed_at == nil

      refute_received :executed
    end
  end

  defp oban_index(children) do
    Enum.find_index(children, fn {id, _pid, _type, _modules} -> id == Oban end)
  end

  defp repo_index(children) do
    Enum.find_index(children, fn {id, _pid, _type, _modules} -> id == SoundShelf.Repo end)
  end
end
