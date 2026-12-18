defmodule SoundShelf.Yoto.RestartCompositionTest do
  @moduledoc """
  Restart composition of the connection persistence (C3) and delivery
  duplicate safety (D2) acceptance cases.

  Each test runs two isolated child VMs against one dedicated throwaway
  database with a real committing pool — never the suite sandbox — so the
  first instance's writes are durable committed facts. The second instance
  is a separate OS process sharing only that database, the storage root and
  the configured key: exactly what survives an application restart, nothing
  in memory. The database name always carries `_restart_` and both children
  re-assert it, so a configuration drift fails closed instead of migrating
  or writing the suite's own database.
  """

  use ExUnit.Case, async: false

  import ExUnit.Assertions

  @moduletag timeout: 180_000

  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  test "the encrypted connection pair survives a restart against the same database and key", %{
    tmp_dir: tmp_dir
  } do
    partition = fresh_database!()

    run_child(epoch1_connection_script(), tmp_dir, partition)
    run_child(epoch2_connection_script(), tmp_dir, partition)
  end

  test "a restart cannot create competing deliveries", %{tmp_dir: tmp_dir} do
    partition = fresh_database!()

    run_child(epoch1_delivery_script(), tmp_dir, partition)
    run_child(epoch2_delivery_script(), tmp_dir, partition)
  end

  # Creates the dedicated throwaway database `sound_shelf_test<partition>`
  # the children re-derive from their own MIX_TEST_PARTITION, and registers
  # its removal. The parent never writes test data itself.
  defp fresh_database! do
    partition = "_restart_#{System.unique_integer([:positive])}"
    database = "sound_shelf_test" <> partition
    repo_config = SoundShelf.Repo.config()

    {:ok, pg} =
      Postgrex.start_link(
        hostname: repo_config[:hostname],
        port: repo_config[:port],
        username: "postgres",
        password: "postgres",
        database: "postgres"
      )

    Postgrex.query!(pg, "CREATE DATABASE #{database}", [])
    GenServer.stop(pg)

    on_exit(fn ->
      {:ok, cleaner} =
        Postgrex.start_link(
          hostname: repo_config[:hostname],
          port: repo_config[:port],
          username: "postgres",
          password: "postgres",
          database: "postgres"
        )

      Postgrex.query(cleaner, "DROP DATABASE IF EXISTS #{database} WITH (FORCE)", [])
      GenServer.stop(cleaner)
    end)

    partition
  end

  # The boot sequence both epochs share: load the real configuration from
  # the same files, re-assert the throwaway database target, and replace the
  # suite's sandbox pool with a real committing pool so epoch-1 writes are
  # durable facts epoch 2 re-reads.
  defp boot_prelude do
    """
    import ExUnit.Assertions
    import Ecto.Query
    Process.put(:restart_stage, 1)
    Mix.start()
    Application.load(:sound_shelf)
    config =
      Config.Reader.merge(
        Config.Reader.read!(System.fetch_env!("RESTART_TEST_CONFIG"), env: :test),
        Config.Reader.read!(System.fetch_env!("RESTART_TEST_RUNTIME"), env: :test)
      )
    Application.put_all_env(config, persistent: true)
    # Expected warning-level events of the delivery flow (a skipped cover is
    # by design) must not break the exact-output sentinel contract.
    Logger.configure(level: :error)
    repo_env = Application.get_env(:sound_shelf, SoundShelf.Repo)
    Application.put_env(:sound_shelf, SoundShelf.Repo, Keyword.put(repo_env, :pool, DBConnection.ConnectionPool))
    repo_config = SoundShelf.Repo.config()
    assert repo_config[:database] == System.fetch_env!("RESTART_TEST_DATABASE")
    assert repo_config[:hostname] == System.fetch_env!("RESTART_TEST_HOST")
    assert String.contains?(repo_config[:database], "_restart_")
    assert repo_config[:pool] == DBConnection.ConnectionPool
    repo_env = Application.get_env(:sound_shelf, SoundShelf.Repo, [])
    refute Keyword.has_key?(repo_env, :url), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket_dir), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :endpoints), "unsupported Repo endpoint selector"
    """
  end

  # Epoch 1 migrates before booting: the application children (Oban above
  # all) must never see an unmigrated schema.
  defp migration_step do
    """
    Process.put(:restart_stage, 2)
    {:ok, _} = Application.ensure_all_started(:ecto_sql)
    {:ok, migration_repo} = SoundShelf.Repo.start_link()
    migrations = Application.app_dir(:sound_shelf, "priv/repo/migrations")
    Ecto.Migrator.run(SoundShelf.Repo, migrations, :up, all: true, log: false)
    GenServer.stop(migration_repo)
    """
  end

  defp connect_step do
    """
    {:ok, _connection} =
      SoundShelf.Yoto.save_connection(%{
        tokens: %{access_token: "restart-access-token", refresh_token: "restart-refresh-token"},
        expires_at: ~U[2030-01-01 00:00:00Z],
        scopes: ["user:content:manage", "offline_access"]
      })
    """
  end

  defp epoch1_connection_script do
    boot_prelude() <>
      migration_step() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      """ <>
      connect_step() <>
      """
      # the pair is committed durable state, not transaction-local
      assert SoundShelf.Yoto.current_connection() != nil
      IO.write("restart-check-ok")
      """
  end

  defp epoch2_connection_script do
    boot_prelude() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      # A separate process with nothing in memory reads the row through the
      # real consumer path: the pair decrypts with the same configured key
      # and the unexpired access token needs no provider contact.
      assert {:ok, "restart-access-token"} = SoundShelf.Yoto.AccessToken.fetch()
      IO.write("restart-check-ok")
      """
  end

  defp epoch1_delivery_script do
    boot_prelude() <>
      migration_step() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      """ <>
      connect_step() <>
      """
      root = System.fetch_env!("SOUND_SHELF_STORAGE_ROOT")
      input = Path.join(System.fetch_env!("RESTART_TEST_TMP"), "input")
      %{ready: ready} = SoundShelf.Yoto.DeliveryFixture.ready_audiobook_in_storage(root, input)
      {:ok, delivery} = SoundShelf.Yoto.accept_delivery(ready.id, private_arguments: %{storage_root: root})
      assert delivery.status == :pending
      assert length(Ash.read!(SoundShelf.Yoto.Delivery)) == 1
      yoto_jobs = SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")
      assert length(yoto_jobs) == 1
      assert hd(yoto_jobs).args == %{"delivery_id" => delivery.id}
      IO.write("restart-check-ok")
      """
  end

  defp epoch2_delivery_script do
    boot_prelude() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      root = System.fetch_env!("SOUND_SHELF_STORAGE_ROOT")

      # The durable state survived the process death untouched: one pending
      # delivery without an association, one still-available ID-only job.
      assert [delivery] = Ash.read!(SoundShelf.Yoto.Delivery)
      assert delivery.status == :pending
      assert delivery.playlist_id == nil
      yoto_jobs = SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")
      assert length(yoto_jobs) == 1
      assert hd(yoto_jobs).state == "available"
      assert hd(yoto_jobs).args == %{"delivery_id" => delivery.id}

      # A duplicate acceptance after the restart is still refused: no
      # second delivery identity, no competing job.
      assert {:error, _} =
        SoundShelf.Yoto.accept_delivery(delivery.audiobook_id, private_arguments: %{storage_root: root})
      assert length(Ash.read!(SoundShelf.Yoto.Delivery)) == 1
      assert length(SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")) == 1

      # The first post-restart execution performs exactly one playlist
      # create at the controlled provider and commits the association.
      Process.put({SoundShelf.Yoto.Client, :req_test_options}, plug: {Req.Test, self()})
      Process.put({SoundShelf.Yoto.TokenClient, :req_test_options}, plug: {Req.Test, self()})
      Req.Test.stub(
        self(),
        SoundShelf.Yoto.ProviderStub.plug(self(), SoundShelf.Yoto.ProviderStub.put_success_responses())
      )
      Process.put(:restart_stage, 5)
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :yoto)

      Process.put(:restart_stage, 6)
      collect = fn collect, acc ->
        receive do
          {:provider_request, request} -> collect.(collect, [request.kind | acc])
        after
          0 -> Enum.reverse(acc)
        end
      end
      before_replay = collect.(collect, [])
      assert Enum.count(before_replay, &(&1 == :create)) == 1
      reloaded = SoundShelf.Yoto.get_delivery!(delivery.id)
      assert reloaded.status == :delivered
      assert reloaded.playlist_id == SoundShelf.Yoto.ProviderStub.card_id()

      # A replayed execution of the same committed arguments performs no
      # remote work at all: a restart cannot produce a competing delivery.
      assert :ok =
        SoundShelf.Yoto.DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
      assert collect.(collect, []) == []
      IO.write("restart-check-ok")
      """
  end

  defp run_child(script, tmp_dir, partition) do
    root = Path.expand("../../..", __DIR__)
    repo_config = SoundShelf.Repo.config()
    database = "sound_shelf_test" <> partition

    env =
      [
        {"MIX_TEST_PARTITION", partition},
        {"PGHOST", repo_config[:hostname]},
        {"PGPORT", Integer.to_string(repo_config[:port])},
        {"RESTART_TEST_DATABASE", database},
        {"RESTART_TEST_HOST", repo_config[:hostname]},
        {"RESTART_TEST_CONFIG", Path.join(root, "config/config.exs")},
        {"RESTART_TEST_RUNTIME", Path.join(root, "config/runtime.exs")},
        {"RESTART_TEST_TMP", tmp_dir},
        {"SOUND_SHELF_YOTO_CLIENT_ID", "synthetic-client-id"},
        {"SOUND_SHELF_YOTO_REDIRECT_URI", "http://localhost:4000/settings/yoto/callback"},
        {"SOUND_SHELF_YOTO_TOKEN_KEY", <<170>> |> :binary.copy(32) |> Base.encode64()},
        {"PLUG_TMPDIR", Path.join(tmp_dir, "plug")},
        {"SOUND_SHELF_STORAGE_ROOT", Path.join(tmp_dir, "storage")},
        {"SOUND_SHELF_MAX_UPLOAD_BYTES", "1073741824"},
        {"DATABASE_URL", "ecto://synthetic:synthetic@localhost/synthetic"},
        {"SECRET_KEY_BASE", String.duplicate("synthetic", 8)},
        {"DATABASE_SSL", "false"},
        {"POOL_SIZE", "2"},
        {"BIND_IP", "127.0.0.1"},
        {"PHX_HOST", "example.test"},
        {"PHX_PORT", "443"},
        {"PHX_SCHEME", "https"},
        {"PORT", "4000"},
        {"PHX_SERVER", nil},
        {"ERL_FLAGS", "+S 2:2"}
      ]
      |> Enum.map(fn {name, value} ->
        {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}
      end)

    # Child failures emit only a fixed stage-bound code, never exception
    # contents: the child handles credential-shaped values.
    wrapped = """
    try do
      #{script}
    rescue
      _ -> System.halt(30 + Process.get(:restart_stage, 0))
    catch
      _, _ -> System.halt(40 + Process.get(:restart_stage, 0))
    end
    """

    executable = System.find_executable("elixir")
    load = Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)])

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        args: load ++ ["-e", wrapped],
        env: env
      ])

    try do
      await_child(port, "", System.monotonic_time(:millisecond) + 90_000)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp await_child(port, output, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        # Never include raw child output in an assertion failure.
        assert byte_size(output) + byte_size(data) <= 1024, "child output exceeded bound"
        await_child(port, output <> data, deadline)

      {^port, {:exit_status, status}} ->
        assert status == 0, "restart child failed with bounded exit code #{status}"
        unless output == "restart-check-ok", do: flunk("unexpected child output")
    after
      remaining ->
        flunk("restart child did not exit within the deadline")
    end
  end
end
