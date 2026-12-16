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
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Storage
  alias SoundShelf.Yoto

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "offline_access"]
  @worker "SoundShelf.Yoto.DeliveryWorker"
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    on_exit(fn ->
      :ok = Sandbox.checkout(Repo, sandbox: false)
      cleanup_committed_rows()
      Sandbox.checkin(Repo)
    end)

    :ok
  end

  test "independent acceptance transactions produce exactly one row and one job", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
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

  test "independent stale retries have exactly one winner", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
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

  test "independent create claims have exactly one winner", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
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
                  send(parent, {ref, {:result, fun.()}})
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

  defp ready_audiobook(root) do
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

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{ready: ready, storage_root: storage_root, master_path: master_path, reference: reference}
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
        "UPDATE yoto_deliveries SET status = 'failed', failure_code = 'create_rejected' WHERE id = $1",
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

  defp cleanup_committed_rows do
    Repo.query!("DELETE FROM yoto_deliveries")

    Repo.query!(
      "DELETE FROM oban_jobs WHERE worker IN ('SoundShelf.Yoto.DeliveryWorker', 'SoundShelf.Library.ImportWorker')"
    )

    Repo.query!("DELETE FROM audiobooks")
    Repo.query!("DELETE FROM yoto_connection")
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
