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

  test "an interrupted create boundary stays inert across a restart", %{tmp_dir: tmp_dir} do
    partition = fresh_database!()

    run_child(epoch1_boundary_script(), tmp_dir, partition)
    run_child(epoch2_boundary_script(), tmp_dir, partition)
  end

  test "a restart preserves a completed association and blocks another send", %{tmp_dir: tmp_dir} do
    partition = fresh_database!()

    run_child(epoch1_delivered_script(), tmp_dir, partition)
    run_child(epoch2_delivered_script(), tmp_dir, partition)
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

  defp connect_step(expires_at \\ "~U[2030-01-01 00:00:00Z]") do
    """
    {:ok, _connection} =
      SoundShelf.Yoto.save_connection(%{
        tokens: %{access_token: "restart-access-token", refresh_token: "restart-refresh-token"},
        expires_at: #{expires_at},
        scopes: ["user:content:manage", "user:content:view", "offline_access"]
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
      connect_step("~U[2020-01-01 00:00:00Z]") <>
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
      # A separate process with nothing in memory decrypts both halves of
      # the pair byte-exact with the same configured key.
      row = Ash.read_one!(SoundShelf.Yoto.Connection)
      assert Ash.load!(row, :tokens).tokens == %{
        access_token: "restart-access-token",
        refresh_token: "restart-refresh-token"
      }
      # The real consumer path: the expired pair refreshes through the
      # controlled provider, which must receive exactly the refresh token
      # the first epoch committed — proof the pair survived usable, not
      # merely present — and the rotated pair is saved before use.
      Process.put({SoundShelf.Yoto.TokenClient, :req_test_options}, plug: {Req.Test, self()})
      script = self()
      Req.Test.stub(self(), fn plug_conn ->
        {:ok, body, plug_conn} = Plug.Conn.read_body(plug_conn)
        send(script, {:refresh_request, URI.decode_query(body)})
        plug_conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(%{
          "access_token" => "restart-new-access-token",
          "refresh_token" => "restart-new-refresh-token",
          "token_type" => "Bearer",
          "expires_in" => 3600,
          "scope" => "user:content:manage user:content:view offline_access"
        }))
      end)
      Process.put(:restart_stage, 5)
      assert {:ok, "restart-new-access-token"} = SoundShelf.Yoto.AccessToken.fetch()
      assert_received {:refresh_request, form}
      assert form["grant_type"] == "refresh_token"
      assert form["refresh_token"] == "restart-refresh-token"
      rotated = Ash.load!(Ash.read_one!(SoundShelf.Yoto.Connection), :tokens)
      assert rotated.tokens == %{
        access_token: "restart-new-access-token",
        refresh_token: "restart-new-refresh-token"
      }
      assert {:ok, "restart-new-access-token"} = SoundShelf.Yoto.AccessToken.fetch()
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

  # The controlled-provider installation and the mailbox collector the
  # epoch-2 scripts share.
  defp provider_step do
    """
    Process.put({SoundShelf.Yoto.Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({SoundShelf.Yoto.TokenClient, :req_test_options}, plug: {Req.Test, self()})
    Req.Test.stub(
      self(),
      SoundShelf.Yoto.ProviderStub.plug(self(), SoundShelf.Yoto.ProviderStub.put_success_responses())
    )
    collect = fn collect, acc ->
      receive do
        {:provider_request, request} -> collect.(collect, [request.kind | acc])
      after
        0 -> Enum.reverse(acc)
      end
    end
    """
  end

  # Epoch 1 of the create-boundary scenario: one delivery is claimed into
  # `creating` (the crash-at-create-entry shape) and another into `unknown`
  # (the lost-reply shape, where the create may have reached the provider).
  defp epoch1_boundary_script do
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
      tmp = System.fetch_env!("RESTART_TEST_TMP")
      %{ready: ready_c} = SoundShelf.Yoto.DeliveryFixture.ready_audiobook_in_storage(root, Path.join(tmp, "input-c"))
      %{ready: ready_u} = SoundShelf.Yoto.DeliveryFixture.ready_audiobook_in_storage(root, Path.join(tmp, "input-u"))
      {:ok, delivery_c} = SoundShelf.Yoto.accept_delivery(ready_c.id, private_arguments: %{storage_root: root})
      {:ok, claimed} = SoundShelf.Yoto.claim_delivery_creation(delivery_c)
      assert claimed.status == :creating
      {:ok, delivery_u} = SoundShelf.Yoto.accept_delivery(ready_u.id, private_arguments: %{storage_root: root})
      {:ok, claimed_u} = SoundShelf.Yoto.claim_delivery_creation(delivery_u)
      {:ok, unknown} = SoundShelf.Yoto.mark_delivery_unknown(claimed_u)
      assert unknown.status == :unknown
      assert length(Ash.read!(SoundShelf.Yoto.Delivery)) == 2
      assert length(SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")) == 2
      IO.write("restart-check-ok")
      """
  end

  # Epoch 2 of the create-boundary scenario: both dangerous states survive
  # the process death untouched, replaying either committed job performs no
  # remote work at all, blind retry stays refused, and no duplicate row or
  # job appears.
  defp epoch2_boundary_script do
    boot_prelude() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      root = System.fetch_env!("SOUND_SHELF_STORAGE_ROOT")

      deliveries = Ash.read!(SoundShelf.Yoto.Delivery)
      assert length(deliveries) == 2
      assert Enum.sort(Enum.map(deliveries, & &1.status)) == [:creating, :unknown]
      assert Enum.all?(deliveries, &(&1.playlist_id == nil))
      original_ids = Enum.sort(Enum.map(deliveries, & &1.id))
      row_snapshots =
        Map.new(deliveries, fn delivery ->
          {delivery.id,
            %{status: delivery.status, audiobook_id: delivery.audiobook_id, playlist_id: delivery.playlist_id}}
        end)
      persisted_jobs = SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")
      assert length(persisted_jobs) == 2
      original_job_ids = Enum.sort(Enum.map(persisted_jobs, & &1.id))
      job_snapshots =
        Map.new(persisted_jobs, fn job ->
          {job.id, %{state: job.state, args: job.args}}
        end)

      # The persisted jobs are exactly one ID-only job per boundary delivery:
      # without this, both jobs could point at one row or at nonexistent
      # deliveries and the inert replay below would prove nothing.
      for job <- persisted_jobs do
        assert map_size(job.args) == 1
        assert Map.has_key?(job.args, "delivery_id")
      end
      assert Enum.sort(Enum.map(persisted_jobs, & &1.args["delivery_id"])) == original_ids

      # The full durable-state invariant, asserted after every operation
      # group: exactly the original rows with unchanged statuses, book
      # associations and playlist associations, and exactly the original
      # jobs with unchanged states and arguments — nothing duplicated,
      # consumed or reassigned.
      assert_unchanged = fn ->
        rows = Ash.read!(SoundShelf.Yoto.Delivery)
        assert Enum.sort(Enum.map(rows, & &1.id)) == original_ids
        for row <- rows do
          snapshot = row_snapshots[row.id]
          assert snapshot != nil
          assert row.status == snapshot.status
          assert row.audiobook_id == snapshot.audiobook_id
          assert row.playlist_id == snapshot.playlist_id
        end
        jobs = SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")
        assert Enum.sort(Enum.map(jobs, & &1.id)) == original_job_ids
        for job <- jobs do
          snapshot = job_snapshots[job.id]
          assert snapshot != nil
          assert job.state == snapshot.state
          assert job.args == snapshot.args
        end
      end
      """ <>
      provider_step() <>
      """
      # Replaying the exact persisted jobs — their own rows, states and
      # arguments, not reconstructed equivalents — performs no remote work.
      Process.put(:restart_stage, 5)
      for job <- persisted_jobs do
        assert :ok = SoundShelf.Yoto.DeliveryWorker.perform(job)
      end
      assert collect.(collect, []) == []
      assert_unchanged.()

      # Another send is blocked at this boundary for both books.
      Process.put(:restart_stage, 6)
      for delivery <- deliveries do
        assert {:error, _} =
          SoundShelf.Yoto.accept_delivery(delivery.audiobook_id, private_arguments: %{storage_root: root})
      end
      assert_unchanged.()

      # Blind retry of the unknown row stays refused without the confirmed
      # operator path, and nothing has moved after it either.
      Process.put(:restart_stage, 7)
      unknown = Enum.find(deliveries, &(&1.status == :unknown))
      assert {:error, _} =
        SoundShelf.Yoto.retry_delivery(unknown, private_arguments: %{storage_root: root})
      assert collect.(collect, []) == []
      assert_unchanged.()
      IO.write("restart-check-ok")
      """
  end

  # Epoch 1 of the completed-association scenario: the delivery drains to
  # `delivered` through the controlled provider before the process dies.
  defp epoch1_delivered_script do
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
      """ <>
      provider_step() <>
      """
      Process.put(:restart_stage, 5)
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :yoto)
      assert collect.(collect, []) == [:upload_url, :put, :poll, :create]
      reloaded = SoundShelf.Yoto.get_delivery!(delivery.id)
      assert reloaded.status == :delivered
      assert reloaded.playlist_id == SoundShelf.Yoto.ProviderStub.card_id()
      IO.write("restart-check-ok")
      """
  end

  # Epoch 2 of the completed-association scenario: the association survives
  # the process death byte-exact, another send stays refused without a
  # duplicate row or job, and a replay performs no remote work.
  defp epoch2_delivered_script do
    boot_prelude() <>
      """
      Process.put(:restart_stage, 3)
      {:ok, _} = Application.ensure_all_started(:sound_shelf)
      Process.put(:restart_stage, 4)
      root = System.fetch_env!("SOUND_SHELF_STORAGE_ROOT")

      assert [delivery] = Ash.read!(SoundShelf.Yoto.Delivery)
      assert delivery.status == :delivered
      assert delivery.playlist_id == SoundShelf.Yoto.ProviderStub.card_id()
      assert is_binary(delivery.playlist_title)
      assert length(SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")) == 1
      """ <>
      provider_step() <>
      """
      Process.put(:restart_stage, 5)
      assert {:error, _} =
        SoundShelf.Yoto.accept_delivery(delivery.audiobook_id, private_arguments: %{storage_root: root})
      assert {:error, _} =
        SoundShelf.Yoto.retry_delivery(delivery, private_arguments: %{storage_root: root})
      assert :ok =
        SoundShelf.Yoto.DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
      assert collect.(collect, []) == []

      reloaded = SoundShelf.Yoto.get_delivery!(delivery.id)
      assert reloaded.status == :delivered
      assert reloaded.playlist_id == SoundShelf.Yoto.ProviderStub.card_id()
      assert length(Ash.read!(SoundShelf.Yoto.Delivery)) == 1
      assert length(SoundShelf.Repo.all(from job in Oban.Job, where: job.queue == "yoto")) == 1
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
