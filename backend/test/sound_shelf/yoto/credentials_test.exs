defmodule SoundShelf.Yoto.CredentialsTest do
  use ExUnit.Case, async: false

  alias SoundShelf.Yoto.Credentials

  setup {SoundShelf.TmpCase, :setup_tagged_tmp_dir}

  test "configuration is absent only when all values are unset" do
    for raw <- [[], [client_id: nil, redirect_uri: nil, token_key: nil]] do
      assert Credentials.configuration(raw) == {:error, :not_configured}
    end

    for keys <- [
          [:client_id],
          [:redirect_uri],
          [:token_key],
          [:client_id, :redirect_uri],
          [:client_id, :token_key],
          [:redirect_uri, :token_key]
        ] do
      config = valid_config() |> Keyword.take(keys)
      assert Credentials.configuration(config) == {:error, :invalid_configuration}
    end
  end

  test "configuration rejects malformed containers and members without raising" do
    for raw <- [
          nil,
          %{},
          :invalid,
          [1],
          [{:client_id, 1, 2}],
          valid_config() ++ [other: nil],
          valid_config() ++ [client_id: "duplicate"]
        ] do
      assert Credentials.configuration(raw) == {:error, :invalid_configuration}
    end

    for field <- [:client_id, :redirect_uri, :token_key],
        value <- ["", " ", "\n", 1, false, [], %{}, <<255>>] do
      assert configured(field, value) == {:error, :invalid_configuration}
    end

    for id <- [
          "has space",
          "has\tcontrol",
          "has\nnewline",
          "has\0null",
          "has\u007Fdelete",
          "has\u0085control",
          "has\u00A0space"
        ] do
      assert configured(:client_id, id) == {:error, :invalid_configuration}
    end
  end

  test "valid configuration preserves strings and decodes only canonical 32-byte keys" do
    for uri <- [
          "https://example.test",
          "https://example.test/",
          "https://example.test:443/cb",
          "http://localhost:8787/cb",
          "http://127.0.0.1/cb",
          "http://[::1]:8787/cb"
        ] do
      assert {:ok, config} = configured(:redirect_uri, uri)

      assert config == %{client_id: "synthetic-client", redirect_uri: uri, token_key: key()}
    end

    encoded = Base.encode64(key())
    noncanonical = String.slice(encoded, 0, 42) <> "F="

    for value <- [
          key(),
          Base.encode16(key()),
          encoded_key(<<0>>, 31),
          encoded_key(<<0>>, 33),
          String.trim_trailing(encoded, "="),
          encoded <> "\n",
          " " <> encoded,
          noncanonical,
          <<255>> |> :binary.copy(32) |> Base.url_encode64(),
          String.duplicate("!", 44)
        ] do
      assert configured(:token_key, value) == {:error, :invalid_configuration}
    end
  end

  test "redirect policy rejects unsafe or unsupported callback forms" do
    for uri <- [
          "relative/cb",
          "//example.test/cb",
          "ftp://example.test/cb",
          "https:/cb",
          "https:///cb",
          "https://",
          "https://user@example.test/cb",
          "https://example.test/cb?",
          "https://example.test/cb?state=x",
          "https://example.test/cb#",
          "https://*.example.test/cb",
          "https://example.test/cb*",
          "https://example.test:0/cb",
          "https://example.test:65536/cb",
          "https://example.test:bad/cb",
          "https://example.test/c b",
          "https://example.test/c\nb",
          "https://example.test/c\\b",
          "http://example.test/cb",
          "http://localhost.example.test/cb",
          "http://127.0.0.2/cb",
          "http://LOCALHOST/cb",
          "http://[::2]/cb"
        ] do
      assert configured(:redirect_uri, uri) == {:error, :invalid_configuration}
    end
  end

  @tag :managed_tmp_dir
  test "Cloak bytes authenticate with fresh IVs and bounded silent failures", %{tmp_dir: tmp_dir} do
    assert_child(
      vault_bootstrap() <>
        """
        import ExUnit.Assertions
        import ExUnit.CaptureLog
        assert capture_log(fn ->
          assert GenServer.call(Vault, :configuration_status) == :ok
          for token <- [<<0>>, <<255, 0, 128>>, "canary-token"] do
            assert {:ok, ciphertext} = Vault.encrypt(token)
            assert %{remainder: <<_iv::binary-size(12), _tag::binary-size(16), body::binary>>} =
              Cloak.Tags.Decoder.decode(ciphertext)
            assert byte_size(body) == byte_size(token)
            assert {:ok, ^token} = Vault.decrypt(ciphertext)
            refute String.starts_with?(ciphertext, "SSYT")
            for offset <- 0..(byte_size(ciphertext) - 1) do
              <<prefix::binary-size(^offset), byte, rest::binary>> = ciphertext
              changed = <<prefix::binary, Bitwise.bxor(byte, 1), rest::binary>>
              assert Vault.decrypt(changed) == {:error, :invalid_credentials}
            end
            for size <- 0..(byte_size(ciphertext) - 1) do
              assert Vault.decrypt(binary_part(ciphertext, 0, size)) == {:error, :invalid_credentials}
            end
            assert Vault.decrypt(ciphertext <> <<0>>) == {:error, :invalid_credentials}
          end
          results =
            1..32
            |> Task.async_stream(fn _ -> Vault.encrypt("repeat") end, max_concurrency: 4)
            |> Enum.map(fn {:ok, {:ok, bytes}} -> bytes end)
          assert length(Enum.uniq(results)) == 32
          for input <- [nil, false, 1, %{}, [], "", "plaintext", "SSYT"] do
            assert Vault.decrypt(input) == {:error, :invalid_credentials}
          end
          for input <- [nil, false, 1, %{}, [], ""] do
            assert Vault.encrypt(input) == {:error, :invalid_credentials}
          end
          for label <- [nil, "default", :ctr, :other] do
            assert Vault.encrypt("synthetic", label) == {:error, :invalid_credentials}
          end
          assert_raise SoundShelf.Yoto.CredentialError, "Yoto credentials: invalid_credentials", fn ->
            Vault.decrypt!("canary-ciphertext")
          end
          assert {:ok, saved} = Vault.encrypt("saved")
          original = Application.fetch_env!(:sound_shelf, Credentials)
          for {raw, reason} <- [{[], :not_configured},
            {[client_id: "partial"], :invalid_configuration},
            {Keyword.put(original, :client_id, "changed"), :encryption_unavailable},
            {Keyword.put(original, :token_key, Base.encode64(:binary.copy(<<1>>, 32))),
              :encryption_unavailable}] do
            Application.put_env(:sound_shelf, Credentials, raw)
            assert GenServer.call(Vault, :configuration_status) == {:error, reason}
            assert Vault.encrypt(nil) == {:error, reason}
            assert Vault.decrypt(saved) == {:error, reason}
          end
          Application.put_env(:sound_shelf, Credentials, original)
          assert Vault.decrypt(saved) == {:ok, "saved"}
          refute inspect(:sys.get_status(Vault)) =~ "token_key"
          GenServer.stop(Vault)
          assert Vault.encrypt("synthetic") == {:error, :encryption_unavailable}
          assert Vault.decrypt(saved) == {:error, :encryption_unavailable}
        end) == ""
        """,
      tmp_dir,
      valid_env()
    )
  end

  @tag :managed_tmp_dir
  test "normal and shutdown stop races return bounded unavailability", %{tmp_dir: tmp_dir} do
    assert_child(
      vault_bootstrap() <>
        """
        import ExUnit.Assertions
        for reason <- [:normal, :shutdown], operation <- [:encrypt, :decrypt] do
          {:ok, ciphertext} = Vault.encrypt("synthetic-stop-race")
          input = if operation == :encrypt, do: "synthetic", else: ciphertext
          pid = Process.whereis(Vault)
          Process.unlink(pid)
          :ok = :sys.suspend(pid)
          parent = self()
          {caller, monitor} = spawn_monitor(fn ->
            receive do
              :go -> send(parent, {:result, self(), apply(Vault, operation, [input])})
            end
          end)
          :erlang.trace(caller, true, [:send])
          send(caller, :go)
          # Observe the real call enqueue, not a sleep or a forged server response.
          assert_receive {:trace, ^caller, :send,
            {:"$gen_call", _from, :configuration_status}, destination}, 1000
          assert destination in [pid, Vault]
          :erlang.trace(caller, false, [:send])
          :ok = :sys.terminate(pid, reason)
          assert_receive {:result, ^caller, {:error, :encryption_unavailable}}, 1000
          assert_receive {:DOWN, ^monitor, :process, ^caller, :normal}, 1000
          {:ok, _} = Vault.start_link()
        end
        """,
      tmp_dir,
      valid_env()
    )
  end

  @tag :managed_tmp_dir
  test "a real bad-key crypto fault is bounded and silent in an isolated vault", %{
    tmp_dir: tmp_dir
  } do
    assert_child(
      vault_bootstrap() <>
        """
        import ExUnit.Assertions
        import ExUnit.CaptureLog
        {:ok, saved} = Vault.encrypt("synthetic-crypto-fault")
        original = :sys.get_state(Vault)
        # Poison only this VM's Cloak cipher cache, leaving the config gate valid.
        :sys.replace_state(Vault, fn config ->
          Keyword.update!(config, :ciphers, fn [default: {cipher, opts}] ->
            [default: {cipher, Keyword.put(opts, :key, <<0>>)}]
          end)
        end)
        :ok = GenServer.call(Vault, :save_config)
        assert GenServer.call(Vault, :configuration_status) == :ok
        assert capture_log(fn ->
          assert Vault.encrypt("synthetic") == {:error, :encryption_unavailable}
          assert Vault.decrypt(saved) == {:error, :encryption_unavailable}
          assert_raise SoundShelf.Yoto.CredentialError,
            "Yoto credentials: encryption_unavailable", fn -> Vault.decrypt!(saved) end
        end) == ""
        :sys.replace_state(Vault, fn _config -> original end)
        :ok = GenServer.call(Vault, :save_config)
        assert Vault.decrypt(saved) == {:ok, "synthetic-crypto-fault"}
        """,
      tmp_dir,
      valid_env()
    )
  end

  @tag :managed_tmp_dir
  test "child-output assertion failures never retain raw output", %{tmp_dir: tmp_dir} do
    failure =
      assert_raise ExUnit.AssertionError, fn ->
        assert_child(~s|IO.write("synthetic-child-output-canary")|, tmp_dir)
      end

    assert failure.message == "unexpected child output"
    refute inspect(failure) =~ "synthetic-child-output-canary"
  end

  @tag :managed_tmp_dir
  test "AshCloak encrypts a private pair and only explicitly loads decrypted values", %{
    tmp_dir: tmp_dir
  } do
    assert_child(
      vault_bootstrap() <>
        """
        import ExUnit.Assertions
        alias SoundShelf.YotoCredentialFixture, as: Fixture
        pair = %{access_token: "synthetic-access", refresh_token: "synthetic-refresh"}
        changeset = Ash.Changeset.for_create(Fixture, :create, %{tokens: pair})
        record = Ash.create!(changeset)
        Process.put(:credential_stage, 13)
        assert %Ash.NotLoaded{} = record.tokens
        assert is_binary(record.encrypted_tokens)
        refute record.encrypted_tokens =~ "synthetic"
        refute inspect(record) =~ "synthetic"
        Process.put(:credential_stage, 14)
        field = Ash.Resource.Info.attribute(Fixture, :encrypted_tokens)
        assert field.sensitive? and not field.public?
        calculation = Ash.Resource.Info.calculation(Fixture, :tokens)
        assert calculation.sensitive? and not calculation.public?
        argument = Enum.find(Ash.Resource.Info.action(Fixture, :create).arguments, &(&1.name == :tokens))
        assert argument.sensitive?
        refute inspect(changeset) =~ "synthetic"
        Process.put(:credential_stage, 15)
        loaded = Ash.load!(record, :tokens)
        assert loaded.tokens == pair
        refute inspect(loaded) =~ "synthetic"
        Process.put(:credential_stage, 16)
        assert AshCloak.Info.cloak_decrypt_by_default!(Fixture) == []
        assert AshCloak.Info.cloak_safe_decode?(Fixture)
        """,
      tmp_dir,
      valid_env()
    )
  end

  @tag :managed_tmp_dir
  test "real runtime configuration is data-only and clears removed values in test and production",
       %{tmp_dir: tmp_dir} do
    script = """
    alias SoundShelf.Yoto.Credentials
    Process.put(:credential_stage, 1)
    runtime = System.fetch_env!("CREDENTIAL_TEST_RUNTIME")
    reader = fn env -> Config.Reader.read!(runtime, env: env) end
    extract = fn config -> config[:sound_shelf][Credentials] end
    baseline = reader.(:test)
    absent = extract.(baseline)
    true = absent == [client_id: nil, redirect_uri: nil, token_key: nil]
    {:error, :not_configured} = Credentials.configuration(absent)
    defaults = [sound_shelf: [{Credentials, [client_id: "old", redirect_uri: "old", token_key: "old"]}]]
    true = extract.(Config.Reader.merge(defaults, baseline)) == absent
    Process.put(:credential_stage, 2)
    # Compile-time asset paths consult Mix; no project tasks or application are started.
    Mix.start()
    compile_config = Config.Reader.read!(System.fetch_env!("CREDENTIAL_TEST_CONFIG"), env: :test)
    true = compile_config[:sound_shelf][:ash_domains] == [SoundShelf.Library, SoundShelf.Yoto]
    true = compile_config[:sound_shelf][Oban][:queues] == [imports: 1, chapters: 1, yoto: 1, maintenance: 1]
    unchanged = fn config ->
      Keyword.delete(config[:sound_shelf], Credentials) ==
        Keyword.delete(baseline[:sound_shelf], Credentials)
    end
    Process.put(:credential_stage, 3)
    prod_baseline = reader.(:prod)
    for {values, expected} <- [
      {["synthetic-client", nil, nil], {:error, :invalid_configuration}},
      {["synthetic-client", "https://example.test/cb", "invalid"], {:error, :invalid_configuration}},
      {["synthetic-client", "https://example.test/cb", Base.encode64(<<0::256>>)], :valid}
    ] do
      for {name, value} <- Enum.zip(
        ~w(SOUND_SHELF_YOTO_CLIENT_ID SOUND_SHELF_YOTO_REDIRECT_URI SOUND_SHELF_YOTO_TOKEN_KEY),
        values
      ) do
        if value, do: System.put_env(name, value), else: System.delete_env(name)
      end
      Process.put(:credential_stage, 4)
      config = reader.(:test)
      true = unchanged.(config)
      for env <- [:test, :prod] do
        actual = reader.(env)
        if env == :prod do
          true = Keyword.delete(actual[:sound_shelf], Credentials) ==
            Keyword.delete(prod_baseline[:sound_shelf], Credentials)
        end
        result = Credentials.configuration(extract.(actual))
        case expected do
          :valid -> {:ok, _} = result
          error -> ^error = result
        end
      end
    end
    Process.put(:credential_stage, 5)
    System.delete_env("DATABASE_URL")
    refused =
      try do
        reader.(:prod)
        false
      rescue
        RuntimeError -> true
      end
    true = refused
    """

    assert_child(script, tmp_dir)
  end

  @tag :managed_tmp_dir
  test "independent VMs reload runtime keys and authenticate only with the same key",
       %{tmp_dir: tmp_dir} do
    bootstrap =
      vault_bootstrap() <>
        """
        file = System.fetch_env!("CREDENTIAL_TEST_ENVELOPE")
        """

    env = valid_env()

    assert_child(
      bootstrap <>
        """
        {:ok, envelope} = Vault.encrypt(<<255, 0, 128, 42>>)
        :ok = File.write(file, envelope, [:exclusive])
        """,
      tmp_dir,
      env
    )

    assert_child(
      bootstrap <>
        """
        {:ok, <<255, 0, 128, 42>>} = Vault.decrypt(File.read!(file))
        """,
      tmp_dir,
      env
    )

    for {value, reason} <- [
          {encoded_key(<<1>>, 32), :invalid_credentials},
          {"invalid", :invalid_configuration},
          {nil, :invalid_configuration}
        ] do
      assert_child(
        bootstrap <>
          """
          {:error, #{inspect(reason)}} = Vault.decrypt(File.read!(file))
          """,
        tmp_dir,
        List.keyreplace(
          env,
          "SOUND_SHELF_YOTO_TOKEN_KEY",
          0,
          {"SOUND_SHELF_YOTO_TOKEN_KEY", value}
        )
      )
    end

    assert_child(
      bootstrap <>
        """
        {:error, :not_configured} = Vault.decrypt(File.read!(file))
        """,
      tmp_dir
    )
  end

  for {scenario, overrides, expected} <- [
        {:absent, [], :not_configured},
        {:partial, [{"SOUND_SHELF_YOTO_CLIENT_ID", "synthetic-client"}], :invalid_configuration},
        {:invalid,
         [
           {"SOUND_SHELF_YOTO_CLIENT_ID", "synthetic-client"},
           {"SOUND_SHELF_YOTO_REDIRECT_URI", "https://example.test/cb"},
           {"SOUND_SHELF_YOTO_TOKEN_KEY", "invalid"}
         ], :invalid_configuration},
        {:valid,
         [
           {"SOUND_SHELF_YOTO_CLIENT_ID", "synthetic-client"},
           {"SOUND_SHELF_YOTO_REDIRECT_URI", "https://example.test/cb"},
           {"SOUND_SHELF_YOTO_TOKEN_KEY", Base.encode64(<<0::256>>)}
         ], :ok}
      ] do
    @tag :managed_tmp_dir
    test "the real application remains isolated with #{scenario} Yoto configuration", %{
      tmp_dir: tmp_dir
    } do
      assert_child(
        application_isolation_script(unquote(expected)),
        tmp_dir,
        unquote(Macro.escape(overrides)) ++
          [
            {"PLUG_TMPDIR", Path.join(tmp_dir, "plug")},
            {"SOUND_SHELF_STORAGE_ROOT", Path.join(tmp_dir, "storage")}
          ]
      )
    end
  end

  defp application_isolation_script(expected) do
    """
    import ExUnit.Assertions
    import Phoenix.ConnTest
    import Plug.Conn, only: [get_resp_header: 2]
    import SoundShelf.Generator
    alias SoundShelf.{Library, Repo, Storage}
    alias SoundShelf.Yoto.{Credentials, Vault}
    Process.put(:credential_stage, 6)
    Mix.start()
    Application.load(:sound_shelf)
    Process.put(:credential_stage, 10)
    config =
      Config.Reader.merge(
        Config.Reader.read!(System.fetch_env!("CREDENTIAL_TEST_CONFIG"), env: :test),
        Config.Reader.read!(System.fetch_env!("CREDENTIAL_TEST_RUNTIME"), env: :test)
      )
    # Match release/config-provider semantics when dependencies have not loaded yet.
    Application.put_all_env(config, persistent: true)
    Logger.configure(level: :warning)
    Process.put(:credential_stage, 11)
    # The configured Repo target must equal the parent's configured target
    # before database/application startup; an inherited-env drift must fail
    # here, not silently land elsewhere. The database name alone is not
    # ownership proof: the configured host and port must equal the values
    # the parent's Repo configured and passed in as PGHOST/PGPORT. Whether
    # that target is disposable and suite-owned is established externally
    # by the suite environment that created the database, not by this match.
    repo_config = SoundShelf.Repo.config()
    assert repo_config[:database] == System.fetch_env!("CREDENTIAL_TEST_DATABASE")
    assert repo_config[:hostname] == System.fetch_env!("CREDENTIAL_TEST_HOST")
    assert repo_config[:port] == String.to_integer(System.fetch_env!("CREDENTIAL_TEST_PORT"))
    assert repo_config[:username] == "postgres"
    assert repo_config[:password] == "postgres"
    # Repo.config() consumes :url while resolving it, and Postgrex prefers
    # :socket/:endpoints over hostname/port — check the raw application env
    # so every non-TCP selector the resolved fields cannot show is refused.
    repo_env = Application.get_env(:sound_shelf, SoundShelf.Repo, [])
    refute Keyword.has_key?(repo_env, :url), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket_dir), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :endpoints), "unsupported Repo endpoint selector"
    # Observe the existing Req/Finch transport without recording request metadata.
    {:ok, _} = Application.ensure_all_started(:telemetry)
    receiver = self()
    :ok = :telemetry.attach(
      :yoto_isolation_http, [:finch, :request, :start],
      fn _, _, _, _ -> send(receiver, :unexpected_http) end, nil
    )
    Process.put(:credential_stage, 12)
    {:ok, _} = Application.ensure_all_started(:sound_shelf)
    Process.put(:credential_stage, 7)
    assert Ash.Domain.Info.resources(SoundShelf.Yoto) == [SoundShelf.Yoto.Connection, SoundShelf.Yoto.Append, SoundShelf.Yoto.Delivery]
    assert Application.fetch_env!(:sound_shelf, :ash_domains) ==
      [SoundShelf.Library, SoundShelf.Yoto]
    children = Supervisor.which_children(SoundShelf.Supervisor)
    assert Enum.sort(Enum.map(children, &elem(&1, 0))) ==
      Enum.sort([SoundShelfWeb.Telemetry, Repo, Oban, DNSCluster, Vault,
        SoundShelf.Yoto.OAuthAttempts, SoundShelf.TaskSupervisor,
        SoundShelf.TestTmp, SoundShelf.Library.ImportProgress,
        Phoenix.PubSub.Supervisor, SoundShelfWeb.Endpoint])
    assert Application.fetch_env!(:sound_shelf, Oban)[:queues] == [imports: 1, chapters: 1, yoto: 1, maintenance: 1]
    assert Oban.config().testing == :manual
    assert Oban.config().queues == []
    case Vault.encrypt("synthetic-token") do
      {:ok, envelope} ->
        assert #{inspect(expected)} == :ok
        assert Vault.decrypt(envelope) == {:ok, "synthetic-token"}
      {:error, reason} ->
        assert reason == #{inspect(expected)}
        assert Vault.decrypt("synthetic-envelope") == {:error, reason}
    end
    Process.put(:credential_stage, 8)
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    try do
      request = fn path -> dispatch(build_conn(), SoundShelfWeb.Endpoint, :get, path) end
      assert request.("/health") |> json_response(:ok) |> Map.fetch!("status") == "ok"
      assert request.("/audiobooks") |> html_response(:ok)
      root = System.fetch_env!("SOUND_SHELF_STORAGE_ROOT")
      input = SoundShelf.MediaFixtures.audio(System.fetch_env!("PLUG_TMPDIR"), "mp3", "libmp3lame")
      {:ok, reference} = Storage.stage_upload(
        %{path: input, filename: "book.mp3"}, %{author: "Synthetic Author", title: "Isolation"},
        root: root, max_upload_bytes: 1_000_000
      )
      book = generate(audiobook(staged_source: reference, title: "Isolation"))
      [job] = Repo.all(Oban.Job)
      assert job.worker == "SoundShelf.Library.ImportWorker"
      assert job.queue == "imports" and job.state == "available"
      assert job.args == %{"audiobook_id" => book.id}
      Process.put(:credential_stage, 9)
      {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: root)
      File.write!(attempt.candidate_path, File.read!(input))
      {:ok, %{master_path: master_path}} = Storage.publish_master(attempt, "Isolation", root: root)
      {:ok, ready} = Library.mark_ready(book, %{}, private_arguments: %{master_path: master_path})
      conn = request.("/audiobooks/\#{ready.id}/download")
      assert conn.status == 200
      assert get_resp_header(conn, "content-type") == ["audio/mpeg"]
      assert conn.resp_body == File.read!(Path.join(root, master_path))
      assert Repo.aggregate(Oban.Job, :count) == 1
      refute_received :unexpected_http
    after
      Ecto.Adapters.SQL.Sandbox.checkin(Repo)
    end
    """
  end

  defp assert_child(script, tmp_dir, overrides \\ []) do
    root = Path.expand("../../..", __DIR__)

    # Bind the child to the parent's configured Repo target, never to
    # ambient inheritance: the partition, host and port come from the
    # parent Repo's configured values, and the child re-asserts the same
    # configured target before database startup. Whether that target is
    # disposable and suite-owned is established by the suite environment
    # that created the database, not by this match. If an earlier test
    # deleted MIX_TEST_PARTITION, the child still lands on the suite's
    # configured database.
    repo_config = SoundShelf.Repo.config()
    suite_database = repo_config[:database]
    suite_hostname = repo_config[:hostname]
    suite_port = repo_config[:port]
    "sound_shelf_test" <> partition = suite_database
    assert is_binary(suite_hostname)
    assert is_integer(suite_port)

    # Repo.config() consumes :url while resolving it, and Postgrex prefers
    # :socket/:endpoints over hostname/port — check the raw application env
    # so every non-TCP selector the resolved fields cannot show is refused.
    repo_env = Application.get_env(:sound_shelf, SoundShelf.Repo, [])
    refute Keyword.has_key?(repo_env, :url), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :socket_dir), "unsupported Repo endpoint selector"
    refute Keyword.has_key?(repo_env, :endpoints), "unsupported Repo endpoint selector"

    env =
      [
        {"MIX_TEST_PARTITION", partition},
        {"PGHOST", suite_hostname},
        {"PGPORT", Integer.to_string(suite_port)},
        {"CREDENTIAL_TEST_DATABASE", suite_database},
        {"CREDENTIAL_TEST_HOST", suite_hostname},
        {"CREDENTIAL_TEST_PORT", Integer.to_string(suite_port)},
        {"SOUND_SHELF_YOTO_CLIENT_ID", nil},
        {"SOUND_SHELF_YOTO_REDIRECT_URI", nil},
        {"SOUND_SHELF_YOTO_TOKEN_KEY", nil},
        {"CREDENTIAL_TEST_RUNTIME", Path.join(root, "config/runtime.exs")},
        {"CREDENTIAL_TEST_CONFIG", Path.join(root, "config/config.exs")},
        {"CREDENTIAL_TEST_ENVELOPE", Path.join(tmp_dir, "envelope")},
        {"PLUG_TMPDIR", tmp_dir},
        {"SOUND_SHELF_STORAGE_ROOT", tmp_dir},
        {"SOUND_SHELF_MAX_UPLOAD_BYTES", "1073741824"},
        {"DATABASE_URL", "ecto://synthetic:synthetic@localhost/synthetic"},
        {"SECRET_KEY_BASE", String.duplicate("synthetic", 8)},
        {"DATABASE_SSL", "false"},
        {"POOL_SIZE", "1"},
        {"BIND_IP", "127.0.0.1"},
        {"PHX_HOST", "example.test"},
        {"PHX_PORT", "443"},
        {"PHX_SCHEME", "https"},
        {"PORT", "4000"},
        {"PHX_SERVER", nil},
        {"ERL_FLAGS", "+S 2:2"}
      ]
      |> Map.new()
      |> Map.merge(Map.new(overrides))
      |> Enum.map(fn {name, value} ->
        {String.to_charlist(name), if(value, do: String.to_charlist(value), else: false)}
      end)

    # Child failures emit only a fixed code, never exceptions containing credentials.
    wrapped = """
    try do
      #{script}
      IO.write("credential-check-ok")
    rescue
      _ -> System.halt(30 + Process.get(:credential_stage, 0))
    catch
      _, _ -> System.halt(40 + Process.get(:credential_stage, 0))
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
      await_child(port, "", System.monotonic_time(:millisecond) + 30_000)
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
        assert status == 0, "credential child failed with bounded exit code #{status}"
        unless output == "credential-check-ok", do: flunk("unexpected child output")
    after
      remaining ->
        flunk("credential child timed out")
    end
  end

  defp vault_bootstrap do
    """
    ExUnit.start(autorun: false)
    alias SoundShelf.Yoto.{Credentials, Vault}
    config = Config.Reader.read!(System.fetch_env!("CREDENTIAL_TEST_RUNTIME"), env: :test)
    Application.put_env(:sound_shelf, Credentials, config[:sound_shelf][Credentials])
    {:ok, _} = Application.ensure_all_started(:cloak)
    {:ok, _} = Vault.start_link()
    """
  end

  defp valid_env do
    [
      {"SOUND_SHELF_YOTO_CLIENT_ID", "synthetic-client"},
      {"SOUND_SHELF_YOTO_REDIRECT_URI", "https://example.test/cb"},
      {"SOUND_SHELF_YOTO_TOKEN_KEY", Base.encode64(key())}
    ]
  end

  defp key, do: :binary.copy(<<0>>, 32)

  defp encoded_key(byte, size), do: byte |> :binary.copy(size) |> Base.encode64()

  defp configured(field, value) do
    valid_config() |> Keyword.put(field, value) |> Credentials.configuration()
  end

  defp valid_config do
    [
      client_id: "synthetic-client",
      redirect_uri: "https://example.test/yoto/callback",
      token_key: Base.encode64(key())
    ]
  end
end
