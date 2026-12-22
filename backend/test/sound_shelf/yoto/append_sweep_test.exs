defmodule SoundShelf.Yoto.AppendSweepTest do
  @moduledoc """
  Reconciliation coverage of the append sweep: stranded rows move in the
  safe direction and live rows are never touched.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.AppendSweep
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.ProviderStub

  @moduletag capture_log: true

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @worker "SoundShelf.Yoto.AppendWorker"
  @playlist_id "hyR7v"
  @playlist_title "Bedtime Stories"
  @owner_user_id "auth0|owner-123"

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})

    {:ok, root: root}
  end

  describe "pending rows" do
    test "a jobless pending row is re-enqueued", %{root: root} do
      {_fixture, append} = accepted_append(root)
      assert finish_job(append.id) == 1
      assert job_count(append.id) == 0

      assert %{reenqueued: 1} = AppendSweep.sweep()

      # The row stays pending and a fresh active job carries exactly its ID.
      assert Yoto.get_append!(append.id).status == :pending

      assert [job] = active_jobs(append.id)
      assert job.args == %{"append_id" => append.id}
    end

    test "a pending row with an active job is untouched", %{root: root} do
      {_fixture, append} = accepted_append(root)

      assert %{reenqueued: 0} = AppendSweep.sweep()
      assert job_count(append.id) == 1
      assert Yoto.get_append!(append.id).status == :pending
    end
  end

  describe "appending rows" do
    test "a real worker crash after the claim becomes unconfirmed with an unrecorded write outcome",
         %{
           root: root
         } do
      {_fixture, append} = accepted_append(root)

      crash =
        {:before_dispatch,
         fn _conn ->
           raise "simulated worker crash after the append claim"
         end}

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, ProviderStub.ready_transcode()}},
          ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
          ProviderStub.get_card_response(valid_card()),
          {:update, crash}
        ])
      )

      assert %{discard: 1} = Oban.drain_queue(queue: :yoto)

      crashed = Yoto.get_append!(append.id)
      assert crashed.status == :appending
      assert crashed.claim_chapter_key == "02"
      assert is_binary(crashed.claim_digest)
      assert [%Oban.Job{state: "discarded"}] = all_jobs(append.id)

      # The crash happened at update dispatch, after the durable claim and
      # evidence commit. `before_dispatch` deliberately records nothing, so
      # local evidence cannot prove whether the write reached the provider;
      # the sweep still settles only to unconfirmed.
      kinds = ProviderStub.provider_request_kinds(5)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card]
      refute_received {:provider_request, %{kind: :update}}

      assert %{unconfirmed: 1} = AppendSweep.sweep()
      assert Yoto.get_append!(append.id).status == :unconfirmed
      refute_received {:provider_request, %{kind: :update}}
    end

    test "an appending row whose executor is gone becomes unconfirmed", %{root: root} do
      {_fixture, append} = accepted_append(root)
      {:ok, claimed} = Yoto.claim_append_write(append)
      assert claimed.status == :appending
      finish_job(append.id)

      assert %{unconfirmed: 1} = AppendSweep.sweep()
      assert Yoto.get_append!(append.id).status == :unconfirmed
    end

    test "a young appending row with a live job is untouched", %{root: root} do
      {_fixture, append} = accepted_append(root)
      {:ok, _claimed} = Yoto.claim_append_write(append)

      assert %{unconfirmed: 0} = AppendSweep.sweep()
      assert Yoto.get_append!(append.id).status == :appending
    end

    test "an appending row older than the deadline margin is unconfirmed even with a live job", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)
      {:ok, _claimed} = Yoto.claim_append_write(append)

      # The job row still looks executing — the node died before Oban could
      # record the end — but no live worker survives its timeout, so the
      # claim age alone proves the executor is gone.
      backdate_claim(append.id, 3_700)

      assert %{unconfirmed: 1} = AppendSweep.sweep()
      assert Yoto.get_append!(append.id).status == :unconfirmed
    end

    test "a settled row is never touched", %{root: root} do
      {_fixture, append} = accepted_append(root)
      {:ok, claimed} = Yoto.claim_append_write(append)
      {:ok, _settled} = Yoto.complete_append(claimed)
      finish_job(append.id)

      assert %{reenqueued: 0, unconfirmed: 0} = AppendSweep.sweep()
      assert Yoto.get_append!(append.id).status == :appended
    end
  end

  # -- Helpers --

  defp accepted_append(root) do
    fixture = ready_fixture(root)
    DeliveryFixture.connect()
    stub_target_valid()

    assert {:ok, append} =
             Yoto.accept_append(fixture.ready.id, @playlist_id,
               private_arguments: %{storage_root: fixture.storage_root}
             )

    ProviderStub.receive_provider_requests(2)
    {fixture, append}
  end

  defp ready_fixture(root) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "input-#{System.unique_integer([:positive])}")
    fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root, nil)

    on_exit(fn ->
      storage_root
      |> Path.join(fixture.ready.storage_directory)
      |> File.rm_rf()
    end)

    fixture
  end

  defp stub_target_valid do
    Req.Test.stub(
      self(),
      ProviderStub.plug(self(), [
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(valid_card())
      ])
    )
  end

  defp valid_card do
    %{
      "cardId" => @playlist_id,
      "title" => @playlist_title,
      "userId" => @owner_user_id,
      "content" => %{
        "chapters" => [
          %{
            "key" => "01",
            "title" => "Chapter 01",
            "tracks" => [
              %{
                "key" => "01",
                "title" => "A track",
                "trackUrl" => "yoto:#gGjBUzB6qONorFiFFe9QXV1iZmbp65-5ty6hCzIA_LQ",
                "type" => "audio",
                "duration" => 60,
                "fileSize" => 480_000,
                "channels" => "mono",
                "format" => "opus",
                "overlayLabel" => "1"
              }
            ]
          }
        ],
        "playbackType" => "linear"
      },
      "metadata" => %{"media" => %{"duration" => 60, "fileSize" => 480_000}}
    }
  end

  # Ends the append's active job as the queue would after a crash: gone
  # without a settlement. Discarded is terminal, so the queue no longer
  # owns it.
  defp finish_job(append_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and
            job.state in ["available", "scheduled", "executing", "retryable", "suspended"] and
            fragment("?->>'append_id' = ?", job.args, ^append_id)
      )

    {count, _rows} = Repo.update_all(query, set: [state: "discarded"])
    count
  end

  defp backdate_claim(append_id, seconds) do
    earlier = DateTime.add(DateTime.utc_now(), -seconds, :second)

    Repo.query!(
      "UPDATE yoto_appends SET updated_at = $1 WHERE id = $2",
      [DateTime.truncate(earlier, :second), Ecto.UUID.dump!(append_id)]
    )
  end

  defp job_count(append_id) do
    append_id |> active_jobs() |> length()
  end

  defp all_jobs(append_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and
            fragment("?->>'append_id' = ?", job.args, ^append_id)
      )

    Repo.all(query)
  end

  defp active_jobs(append_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and
            job.state in ["available", "scheduled", "executing", "retryable", "suspended"] and
            fragment("?->>'append_id' = ?", job.args, ^append_id)
      )

    Repo.all(query)
  end
end
