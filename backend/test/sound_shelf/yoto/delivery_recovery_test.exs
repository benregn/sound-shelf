defmodule SoundShelf.Yoto.DeliveryRecoveryTest do
  @moduledoc """
  The two guarded operator recovery actions and their controlled rehearsals.

  The rehearsals model the runbook against the controlled provider: the
  provider's own recorded requests are the playlist state the operator
  confirms in the Yoto app. No real account, portal, upload or token call
  is involved.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Library
  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.Delivery
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.ProviderStub
  alias SoundShelf.Yoto.TokenClient

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @worker "SoundShelf.Yoto.DeliveryWorker"
  @import_worker "SoundShelf.Library.ImportWorker"
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]
  @card_id ProviderStub.card_id()

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})

    {:ok, root: root}
  end

  describe "guard refusals" do
    test "both actions refuse every active job state, however old, without a write", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)

      for state <- @active_states do
        set_delivery_job_state(delivery.id, state)
        backdate_delivery_job(delivery.id)

        assert {:error, attach_error} = attach(delivery, @card_id, "Confirmed Title")
        assert error_code(attach_error) == :active_job

        assert {:error, retry_error} = recovery_retry(delivery)
        assert error_code(retry_error) == :active_job

        persisted = Yoto.get_delivery!(delivery.id)
        assert persisted.status == :unknown
        assert persisted.playlist_id == nil
        assert delivery_job_total(delivery.id) == 1
      end
    end

    test "both actions refuse terminal states and pending rows", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)

      for status <- [:pending, :delivered, :failed] do
        seeded = seed_delivery_state(delivery, status)

        assert {:error, attach_error} = attach(seeded, @card_id, "Confirmed Title")
        assert %Ash.Error.Invalid{} = attach_error

        assert {:error, retry_error} = recovery_retry(seeded)
        assert %Ash.Error.Invalid{} = retry_error

        assert Yoto.get_delivery!(delivery.id).status == status
      end

      assert_delivery_library_intact(fixture, delivery)
    end

    test "an attach cannot overwrite an existing association", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      seeded =
        seed_delivery_state(delivery, :creating, playlist_id: "aaaaA", playlist_title: "Existing")

      assert {:error, error} = attach(seeded, @card_id, "Confirmed Title")
      assert error_code(error) == :playlist_attached

      assert {:error, retry_error} = recovery_retry(seeded)
      assert error_code(retry_error) == :playlist_attached

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :creating
      assert persisted.playlist_id == "aaaaA"
      assert persisted.playlist_title == "Existing"
      assert delivery_job_total(delivery.id) == 1
    end

    test "a stale record cannot attach or retry after the row moved on", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)
      stale = Yoto.get_delivery!(delivery.id)

      assert {:ok, attached} = attach(delivery, @card_id, "Confirmed Title")
      assert attached.status == :delivered

      assert {:error, error} = attach(stale, "aaaaA", "Other Title")
      assert %Ash.Error.Invalid{} = error

      assert {:error, retry_error} = recovery_retry(stale)
      assert %Ash.Error.Invalid{} = retry_error

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert persisted.playlist_title == "Confirmed Title"
      assert delivery_job_total(delivery.id) == 1
    end

    test "malformed IDs and titles write nothing", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      for {playlist_id, title} <- [
            {"BAD-!", "Title"},
            {"TOOLONG", "Title"},
            {"abc", "Title"},
            {@card_id, ""},
            {@card_id, "   "},
            {@card_id, String.duplicate("x", 141)}
          ] do
        assert {:error, error} = attach(delivery, playlist_id, title)
        assert %Ash.Error.Invalid{} = error
      end

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :unknown
      assert persisted.playlist_id == nil
      assert delivery_job_total(delivery.id) == 1
    end

    test "missing and false confirmations are refused without a write", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      assert {:error, error} =
               delivery
               |> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{
                 confirm_no_playlist: false
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{} = error

      assert {:error, missing} =
               delivery
               |> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{})
               |> Ash.update()

      assert %Ash.Error.Invalid{} = missing

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :unknown
      assert delivery_job_total(delivery.id) == 1
    end

    test "ordinary retry still refuses uncertain rows before and after a refused recovery", %{
      root: root
    } do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      for status <- [:creating, :unknown] do
        seeded = seed_delivery_state(delivery, status)

        assert {:error, ordinary} = Yoto.retry_delivery(seeded)
        assert %Ash.Error.Invalid{} = ordinary

        set_delivery_job_state(delivery.id, "executing")

        assert {:error, guarded} = recovery_retry(seeded)
        assert error_code(guarded) == :active_job

        finish_delivery_job(delivery.id)

        assert {:error, still_refused} = Yoto.retry_delivery(seeded)
        assert %Ash.Error.Invalid{} = still_refused

        assert Yoto.get_delivery!(delivery.id).status == status
      end
    end

    test "a refused job insertion rolls the recovery retry back", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      Repo.query!(
        "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_deliveries CHECK (worker <> 'SoundShelf.Yoto.DeliveryWorker') NOT VALID"
      )

      capture_log(fn ->
        assert_raise Ash.Error.Unknown, ~r/blocked_deliveries/, fn ->
          recovery_retry(Yoto.get_delivery!(delivery.id))
        end
      end)

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :unknown
      assert persisted.playlist_id == nil

      assert [%Oban.Job{state: "discarded"}] = all_delivery_jobs(delivery.id)
    end

    test "neither action accepts a caller-controlled status or association", %{root: root} do
      {_fixture, delivery} = uncertain_delivery(root)
      finish_delivery_job(delivery.id)

      attach_action = Ash.Resource.Info.action(Delivery, :attach_confirmed_playlist)
      retry_action = Ash.Resource.Info.action(Delivery, :retry_after_confirmed_absence)

      assert attach_action.accept == []
      assert retry_action.accept == []

      assert attach_action.arguments
             |> Enum.filter(& &1.public?)
             |> Enum.map(& &1.name) == [:playlist_id, :playlist_title]

      assert retry_action.arguments
             |> Enum.filter(& &1.public?)
             |> Enum.map(& &1.name) == [:confirm_no_playlist]

      assert {:error, error} =
               delivery
               |> Ash.Changeset.for_update(:attach_confirmed_playlist, %{
                 playlist_id: @card_id,
                 playlist_title: "Confirmed",
                 status: :delivered,
                 failure_code: :upload_failed
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{} = error
    end
  end

  describe "rehearsal: the playlist exists" do
    test "lost reply, confirmed in the app, attached by hand", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)

      # The controlled provider records the create and loses the reply.
      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, ProviderStub.ready_transcode()}},
          {:create, {:transport, :closed}}
        ])
      )

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :unknown
      assert persisted.playlist_id == nil

      # Exactly one create reached the controlled provider: the recorded
      # create is the playlist the operator finds in the Yoto app.
      requests = ProviderStub.receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
      create = List.last(requests)
      assert create.json["title"] == fixture.ready.title

      # While the original job is active, both actions refuse without changes.
      set_delivery_job_state(delivery.id, "executing")
      uncertain = Yoto.get_delivery!(delivery.id)

      assert {:error, attach_refused} = attach(uncertain, @card_id, fixture.ready.title)
      assert error_code(attach_refused) == :active_job

      assert {:error, retry_refused} = recovery_retry(uncertain)
      assert error_code(retry_refused) == :active_job

      assert Yoto.get_delivery!(delivery.id).status == :unknown

      # The operator positively verifies the original job has stopped: its
      # recorded state is terminal, and no active job remains.
      finish_delivery_job(delivery.id)
      assert [%Oban.Job{state: "discarded"}] = all_delivery_jobs(delivery.id)

      # The operator confirms the playlist in the Yoto app — the controlled
      # provider's recorded create — and attaches its exact ID and title.
      assert {:ok, attached} =
               attach(Yoto.get_delivery!(delivery.id), @card_id, create.json["title"])

      assert attached.id == delivery.id
      assert attached.status == :delivered
      assert attached.playlist_id == @card_id
      assert attached.playlist_title == fixture.ready.title
      assert attached.failure_code == nil

      # The attach performed no provider call and inserted no job.
      refute_received {:provider_request, _request}
      assert delivery_job_total(delivery.id) == 1

      # The operator path announced the committed repair.
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id

      # Replay stays inert: no second create, no further request.
      reinsert_delivery_job(delivery.id)
      assert %{success: 1} = drain_yoto()
      refute_received {:provider_request, _request}
      assert Yoto.get_delivery!(delivery.id).status == :delivered
    end
  end

  describe "rehearsal: no playlist exists" do
    test "crash at create entry, confirmed absence, one replacement job", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)

      crash =
        {:before_dispatch,
         fn _conn ->
           send(self(), {:status_at_create_entry, Yoto.get_delivery!(delivery.id).status})
           raise "simulated create entry crash"
         end}

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, ProviderStub.ready_transcode()}},
          {:create, crash}
        ])
      )

      assert %{discard: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :creating
      assert persisted.playlist_id == nil
      assert_received {:status_at_create_entry, :creating}

      # Zero creates reached the controlled provider: the crash happened
      # before the create was dispatched, so no playlist can exist.
      assert ProviderStub.provider_request_kinds(3) == [:upload_url, :put, :poll]
      refute_received {:provider_request, _request}

      # The crashed original job is terminal: it is never rerun.
      assert [%Oban.Job{state: "discarded"}] = all_delivery_jobs(delivery.id)

      # The settled discard announces itself, so an open page reads again.
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id

      # While the job is active, neither action may change the row.
      set_delivery_job_state(delivery.id, "executing")
      uncertain = Yoto.get_delivery!(delivery.id)

      assert {:error, attach_refused} = attach(uncertain, @card_id, "Confirmed")
      assert error_code(attach_refused) == :active_job

      assert {:error, retry_refused} = recovery_retry(uncertain)
      assert error_code(retry_refused) == :active_job

      finish_delivery_job(delivery.id)

      # Without the explicit confirmation the row stays blocked.
      assert {:error, unconfirmed} =
               delivery.id
               |> Yoto.get_delivery!()
               |> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{
                 confirm_no_playlist: false
               })
               |> Ash.update()

      assert %Ash.Error.Invalid{} = unconfirmed
      assert Yoto.get_delivery!(delivery.id).status == :creating

      # The operator confirms absence in the controlled provider state —
      # no create was ever recorded — and authorizes the retry.
      assert {:ok, retried} = recovery_retry(Yoto.get_delivery!(delivery.id))

      assert retried.id == delivery.id
      assert retried.status == :pending
      assert retried.failure_code == nil
      assert retried.playlist_id == nil

      assert [%Oban.Job{args: replacement_args}] = active_delivery_jobs(delivery.id)
      assert replacement_args == %{"delivery_id" => delivery.id}
      assert delivery_job_total(delivery.id) == 2

      # The replacement job drains through the controlled success path and
      # exactly one create happens in total.
      Req.Test.stub(self(), ProviderStub.plug(self(), ProviderStub.put_success_responses()))

      assert %{success: 1} = drain_yoto()

      delivered = Yoto.get_delivery!(delivery.id)
      assert delivered.status == :delivered
      assert delivered.playlist_id == @card_id

      requests = ProviderStub.receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
      refute_received {:provider_request, _request}
    end

    test "an inconclusive observation leaves the row blocked", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)

      crash = {:before_dispatch, fn _conn -> raise "simulated create entry crash" end}

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, ProviderStub.ready_transcode()}},
          {:create, crash}
        ])
      )

      assert %{discard: 1} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :creating

      # The operator cannot tell whether a playlist exists, so they take no
      # action: the delivery stays uncertain and ordinary retry stays refused.
      seeded = Yoto.get_delivery!(delivery.id)

      assert {:error, ordinary} = Yoto.retry_delivery(seeded)
      assert %Ash.Error.Invalid{} = ordinary

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :creating
      assert persisted.playlist_id == nil

      controls = Yoto.delivery_controls!(fixture.ready.id)
      assert controls.delivery.status == :creating
      assert controls.job_active == false
      assert controls.retry == nil

      assert_library_row_intact(fixture)
    end
  end

  defp accepted_delivery(root) do
    fixture = ready_fixture(root)
    DeliveryFixture.connect()

    assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)

    {fixture, delivery}
  end

  # A delivery in the uncertain `unknown` state with its original job
  # history, produced through the real actions rather than the worker.
  defp uncertain_delivery(root) do
    {fixture, delivery} = accepted_delivery(root)
    assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
    assert {:ok, unknown} = Yoto.mark_delivery_unknown(claimed)
    assert unknown.status == :unknown

    {fixture, unknown}
  end

  defp ready_fixture(root) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "input-#{System.unique_integer([:positive])}")
    fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    fixture
  end

  defp subscribe_delivery(ready) do
    Phoenix.PubSub.subscribe(SoundShelf.PubSub, Yoto.delivery_topic!(ready.id))
  end

  defp attach(delivery, playlist_id, playlist_title) do
    delivery
    |> Ash.Changeset.for_update(:attach_confirmed_playlist, %{
      playlist_id: playlist_id,
      playlist_title: playlist_title
    })
    |> Ash.update()
  end

  defp recovery_retry(delivery) do
    delivery
    |> Ash.Changeset.for_update(:retry_after_confirmed_absence, %{confirm_no_playlist: true})
    |> Ash.update()
  end

  defp drain_yoto, do: Oban.drain_queue(queue: :yoto)

  defp set_delivery_job_state(delivery_id, state) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.update_all(query, set: [state: state, attempted_at: DateTime.utc_now()])
  end

  defp finish_delivery_job(delivery_id, state \\ "discarded") do
    set_delivery_job_state(delivery_id, state)
  end

  defp backdate_delivery_job(delivery_id) do
    old = DateTime.shift(DateTime.utc_now(), day: -30)

    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.update_all(query, set: [inserted_at: old, scheduled_at: old, attempted_at: old])
  end

  defp seed_delivery_state(delivery, status, fields \\ []) do
    failure_code = database_value(Keyword.get(fields, :failure_code))

    {:ok, %{num_rows: 1}} =
      Repo.query(
        """
        UPDATE yoto_deliveries
        SET status = $2, failure_code = $3, playlist_id = $4, playlist_title = $5
        WHERE id = $1
        """,
        [
          Ecto.UUID.dump!(delivery.id),
          database_value(status),
          failure_code,
          Keyword.get(fields, :playlist_id),
          Keyword.get(fields, :playlist_title)
        ]
      )

    Yoto.get_delivery!(delivery.id)
  end

  defp database_value(nil), do: nil
  defp database_value(value) when is_atom(value), do: Atom.to_string(value)
  defp database_value(value), do: value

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

  defp delivery_job_total(delivery_id) do
    delivery_id
    |> all_delivery_jobs()
    |> Enum.count()
  end

  defp reinsert_delivery_job(delivery_id) do
    job =
      Oban.Job.new(%{"delivery_id" => delivery_id},
        worker: @worker,
        queue: :yoto,
        max_attempts: 1,
        unique: [
          period: :infinity,
          states: [:available, :scheduled, :executing, :retryable, :suspended],
          keys: [:delivery_id]
        ]
      )

    assert {:ok, _job} = Oban.insert(job)
  end

  # The recovery left the audiobook, its master, its download resolution
  # and its import history exactly as they were.
  defp assert_delivery_library_intact(fixture, delivery) do
    assert Yoto.get_delivery!(delivery.id).id == delivery.id
    assert_library_row_intact(fixture)
  end

  defp assert_library_row_intact(fixture) do
    book = Library.get_audiobook!(fixture.ready.id)
    assert book.state == :ready
    assert book.master_path == fixture.ready.master_path

    assert {:ok, %{outcome: :available}} = Library.master_download(fixture.ready.id)

    # Delivery recovery never starts an import: the import job history of
    # the book is exactly the fixture's own initial job.
    import_job_query =
      from(job in Oban.Job,
        where: job.worker == ^@import_worker and job.args["audiobook_id"] == ^fixture.ready.id,
        select: count(job.id)
      )

    import_jobs = Repo.all(import_job_query)

    assert import_jobs == [1]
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
