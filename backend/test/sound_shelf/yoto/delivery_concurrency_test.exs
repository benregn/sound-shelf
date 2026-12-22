defmodule SoundShelf.Yoto.DeliveryConcurrencyTest do
  @moduledoc """
  Committed database races between independent connections.

  The ordinary sandbox serializes callers through one shared connection. These
  tests intentionally use non-sandbox checkouts and clean up their committed
  rows, so the unique-index and atomic-update guards race for real.
  """

  use ExUnit.Case, async: false

  import Ecto.Query
  import SoundShelf.Generator
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias Ecto.Adapters.SQL.Sandbox
  alias SoundShelf.Library
  alias SoundShelf.Library.Audiobook
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Delivery
  alias SoundShelf.Yoto.DeliveryFixture

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "user:content:view", "offline_access"]
  @worker "SoundShelf.Yoto.DeliveryWorker"
  @import_worker "SoundShelf.Library.ImportWorker"
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]
  # Serializes cooperating committed-fixture runs sharing this test database;
  # the singleton connection row cannot be namespaced per test.
  @singleton_lock_key 170_206_001

  setup %{tmp_dir: tmp_dir} do
    :ok = Sandbox.checkout(Repo, sandbox: false)
    {lock_pid, lock_ref} = acquire_singleton_lock()

    original_connection = connection_snapshot()
    ownership_file = Path.join(tmp_dir, "owned-audiobooks")
    File.write!(ownership_file, "")

    on_exit(fn ->
      try do
        :ok = Sandbox.checkout(Repo, sandbox: false)
        cleanup_committed_rows(ownership_file, original_connection)
        Sandbox.checkin(Repo)
      after
        release_singleton_lock(lock_pid, lock_ref)
      end
    end)

    {:ok, ownership_file: ownership_file}
  end

  test "independent acceptance transactions produce exactly one row and one job", %{
    tmp_dir: root,
    ownership_file: ownership_file
  } do
    fixture = ready_audiobook(root, ownership_file)
    connect()

    results =
      independent_results(2, fn ->
        accept(fixture.ready.id, fixture.storage_root)
      end)

    assert Enum.count(results, &match?({:ok, _delivery}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    for {:error, error} <- results do
      assert error_code(error) == :duplicate
    end

    assert delivery_count() == 1
    assert {:ok, accepted} = Enum.find(results, &match?({:ok, _delivery}, &1))
    assert [job] = active_delivery_jobs(accepted.id)
    assert job.args == %{"delivery_id" => accepted.id}
    assert job.worker == @worker
    assert job.queue == "yoto"
    assert job.max_attempts == 1
  end

  test "independent stale retries have exactly one winner", %{
    tmp_dir: root,
    ownership_file: ownership_file
  } do
    fixture = ready_audiobook(root, ownership_file)
    connect()

    assert {:ok, delivery} = accept(fixture.ready.id, fixture.storage_root)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)

    results =
      independent_results(2, fn ->
        retry(failed, fixture.storage_root)
      end)

    assert Enum.count(results, &match?({:ok, _delivery}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    for {:error, error} <- results do
      refute error_code(error) == :active_job
    end

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :pending
    assert persisted.failure_code == nil
    assert active_delivery_job_total(delivery.id) == 1
    assert delivery_job_total(delivery.id) == 2
  end

  test "independent create claims have exactly one winner", %{
    tmp_dir: root,
    ownership_file: ownership_file
  } do
    fixture = ready_audiobook(root, ownership_file)
    connect()

    assert {:ok, pending} = accept(fixture.ready.id, fixture.storage_root)

    results =
      independent_results(2, fn ->
        Yoto.claim_delivery_creation(pending)
      end)

    assert Enum.count(results, &match?({:ok, _delivery}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    persisted = Yoto.get_delivery!(pending.id)
    assert persisted.status == :creating
    assert delivery_job_total(pending.id) == 1
  end

  test "independent attach and absence retry on one uncertain record have exactly one winner", %{
    tmp_dir: root,
    ownership_file: ownership_file
  } do
    fixture = configured_ready_audiobook(root, ownership_file)
    connect()

    assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)
    assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
    assert {:ok, uncertain} = Yoto.mark_delivery_unknown(claimed)
    assert uncertain.status == :unknown
    finish_delivery_job(delivery.id)

    results =
      independent_results(2, fn index ->
        case index do
          1 ->
            uncertain
            |> Ash.Changeset.for_update(:attach_confirmed_playlist, %{
              playlist_id: "AB12C",
              playlist_title: "Concurrent Confirmed"
            })
            |> Ash.update()

          2 ->
            uncertain
            |> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{
              confirm_no_playlist: true
            })
            |> Ash.update()
        end
      end)

    assert Enum.count(results, &match?({:ok, _delivery}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    persisted = Yoto.get_delivery!(delivery.id)

    case persisted.status do
      :delivered ->
        assert persisted.playlist_id == "AB12C"
        assert persisted.playlist_title == "Concurrent Confirmed"
        assert active_delivery_job_total(delivery.id) == 0
        assert delivery_job_total(delivery.id) == 1

      :pending ->
        assert persisted.playlist_id == nil
        assert active_delivery_job_total(delivery.id) == 1
        assert delivery_job_total(delivery.id) == 2

      other ->
        flunk("recovery race left an unexpected status: #{other}")
    end
  end

  defp acquire_singleton_lock do
    parent = self()
    ref = make_ref()

    pid =
      spawn(fn ->
        :ok = Sandbox.checkout(Repo, sandbox: false)
        Repo.query!("SELECT pg_advisory_lock($1)", [@singleton_lock_key])
        send(parent, {ref, :locked})

        receive do
          {^ref, :release} -> :ok
        end

        Repo.query!("SELECT pg_advisory_unlock($1)", [@singleton_lock_key])
        Sandbox.checkin(Repo)
      end)

    receive do
      {^ref, :locked} -> {pid, ref}
    after
      30_000 -> flunk("timed out waiting for the committed delivery-test lock")
    end
  end

  defp release_singleton_lock(pid, ref) do
    monitor = Process.monitor(pid)
    send(pid, {ref, :release})

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    after
      5_000 -> raise "the committed delivery-test lock was not released"
    end
  end

  defp independent_results(count, fun) do
    parent = self()

    callers =
      for index <- 1..count do
        ref = make_ref()

        pid =
          spawn(fn ->
            :ok = Sandbox.checkout(Repo, sandbox: false)
            send(parent, {ref, :ready})

            try do
              receive do
                {^ref, :start} ->
                  result = if is_function(fun, 1), do: fun.(index), else: fun.()
                  send(parent, {ref, {:result, result}})
              end
            after
              Sandbox.checkin(Repo)
            end
          end)

        {index, pid, ref}
      end

    for {_index, _pid, ref} <- callers do
      receive do
        {^ref, :ready} -> :ok
      after
        5_000 -> flunk("an independent database caller did not become ready")
      end
    end

    for {_index, pid, ref} <- callers, do: send(pid, {ref, :start})

    for {_index, _pid, ref} <- callers do
      receive do
        {^ref, {:result, result}} -> result
      after
        10_000 -> flunk("an independent database caller did not finish")
      end
    end
  end

  defp connect do
    assert {:ok, connection} =
             Yoto.save_connection(%{
               tokens: @pair,
               expires_at: ~U[2030-01-01 00:00:00Z],
               scopes: @scopes
             })

    connection
  end

  defp accept(audiobook_id, storage_root) do
    Yoto.accept_delivery(audiobook_id,
      private_arguments: %{storage_root: storage_root, probe: &short_probe/1}
    )
  end

  defp retry(delivery, storage_root) do
    Yoto.retry_delivery(delivery,
      private_arguments: %{storage_root: storage_root, probe: &short_probe/1}
    )
  end

  defp short_probe(_path), do: {:ok, %{duration: 1.0}}

  defp ready_audiobook(root, ownership_file) do
    storage_root = Path.join(root, "storage")
    input_root = Path.join(root, "input")
    title = "The Concurrent Book #{System.unique_integer([:positive])}"
    File.mkdir_p!(input_root)

    input = MediaFixtures.audio(input_root, "mp3", "libmp3lame")

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.mp3"},
               %{author: "A. Writer", title: title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference, title: title))
    File.write!(ownership_file, audiobook.id <> "\n", [:append])

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{ready: ready, storage_root: storage_root, master_path: master_path, reference: reference}
  end

  defp configured_ready_audiobook(root, ownership_file) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "configured-input")
    fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)
    File.write!(ownership_file, fixture.ready.id <> "\n", [:append])

    on_exit(fn ->
      storage_directory = Path.join(storage_root, fixture.ready.storage_directory)
      File.rm_rf(storage_directory)
    end)

    fixture
  end

  defp finish_delivery_job(delivery_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.update_all(query, set: [state: "discarded", attempted_at: DateTime.utc_now()])
  end

  defp mark_failed(delivery) do
    {:ok, %{num_rows: 1}} =
      Repo.query(
        "UPDATE yoto_deliveries SET status = 'failed', failure_code = 'upload_failed' WHERE id = $1",
        [Ecto.UUID.dump!(delivery.id)]
      )

    Yoto.get_delivery!(delivery.id)
  end

  defp delivery_count do
    query = from(row in "yoto_deliveries", select: count(row.id))
    Repo.one(query)
  end

  defp delivery_job_total(delivery_id) do
    delivery_id
    |> all_delivery_jobs()
    |> Enum.count()
  end

  defp active_delivery_job_total(delivery_id) do
    delivery_id
    |> active_delivery_jobs()
    |> Enum.count()
  end

  defp all_delivery_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.all(query)
  end

  defp active_delivery_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id and
            job.state in ^@active_states
      )

    Repo.all(query)
  end

  defp cleanup_committed_rows(ownership_file, original_connection) do
    ownership_file
    |> File.read!()
    |> String.split("\n", trim: true)
    |> cleanup_owned_audiobooks()

    restore_connection(original_connection)
  end

  defp cleanup_owned_audiobooks([]), do: :ok

  defp cleanup_owned_audiobooks(audiobook_ids) do
    delivery_query =
      from(row in Delivery,
        where: row.audiobook_id in ^audiobook_ids,
        select: row.id
      )

    delivery_ids = Repo.all(delivery_query)

    for delivery_id <- delivery_ids do
      delivery_job_query =
        from(job in Oban.Job,
          where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
        )

      Repo.delete_all(delivery_job_query)
    end

    for audiobook_id <- audiobook_ids do
      import_job_query =
        from(job in Oban.Job,
          where: job.worker == ^@import_worker and job.args["audiobook_id"] == ^audiobook_id
        )

      Repo.delete_all(import_job_query)
    end

    delivery_query = from(row in Delivery, where: row.audiobook_id in ^audiobook_ids)
    audiobook_query = from(row in Audiobook, where: row.id in ^audiobook_ids)

    Repo.delete_all(delivery_query)
    Repo.delete_all(audiobook_query)
  end

  defp connection_snapshot do
    case Repo.query!("""
         SELECT id, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at
         FROM yoto_connection
         WHERE slot = 1
         """) do
      %{rows: []} -> nil
      %{rows: [row]} -> row
    end
  end

  defp restore_connection(original_connection) do
    case connection_snapshot() do
      nil -> :ok
      [id | _rest] -> Repo.query!("DELETE FROM yoto_connection WHERE id = $1", [id])
    end

    if original_connection do
      Repo.query!(
        """
        INSERT INTO yoto_connection
          (id, encrypted_tokens, expires_at, scopes, reconnect_required, inserted_at, updated_at, slot)
        VALUES ($1, $2, $3, $4, $5, $6, $7, 1)
        """,
        original_connection
      )
    end
  end

  defp error_code(error) do
    error
    |> error_codes()
    |> Enum.find(& &1)
  end

  defp error_codes(%{errors: errors}) when is_list(errors) do
    Enum.flat_map(errors, &error_codes/1)
  end

  defp error_codes(%{vars: vars}) do
    case vars_code(vars) do
      nil -> []
      code when is_atom(code) -> [code]
      code when is_binary(code) -> [String.to_existing_atom(code)]
    end
  end

  defp error_codes(_error), do: []

  defp vars_code(vars) when is_list(vars) or is_map(vars) do
    Enum.find_value(vars, fn
      {:code, value} -> value
      {"code", value} -> value
      _entry -> nil
    end)
  end

  defp vars_code(_vars), do: nil
end
