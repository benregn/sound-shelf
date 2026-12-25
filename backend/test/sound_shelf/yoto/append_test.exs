defmodule SoundShelf.Yoto.AppendTest do
  @moduledoc """
  Acceptance and concurrency behavior of Yoto playlist appends.

  Every test uses the controlled provider boundary. No real network
  traffic occurs.
  """

  use SoundShelf.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Append
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.ProviderStub

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @playlist_id "hyR7v"
  @playlist_title "Bedtime Stories"
  @owner_user_id "auth0|owner-123"
  @worker "SoundShelf.Yoto.AppendWorker"

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})

    {:ok, root: root}
  end

  describe "accept_append" do
    test "accepts one eligible audiobook for a valid owned target", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, append} =
               Yoto.accept_append(fixture.ready.id, @playlist_id,
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert append.audiobook_id == fixture.ready.id
      assert append.playlist_id == @playlist_id
      assert append.playlist_title == @playlist_title
      assert append.owner_user_id == @owner_user_id
      assert append.status == :pending
      assert append.failure_code == nil

      assert [job] = append_jobs(append.id)
      assert job.args == %{"append_id" => append.id}
      assert job.worker == @worker
      assert job.queue == "yoto"
      assert job.max_attempts == 1
      assert job.state == "available"

      requests = ProviderStub.receive_provider_requests(2)
      assert Enum.map(requests, & &1.kind) == [:list_mine, :get_card]
    end

    test "marked acceptance snapshots positions and still freezes the target", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      stub_target_valid()

      assert {:ok, append} =
               Yoto.accept_append(
                 fixture.ready.id,
                 @playlist_id,
                 %{segmentation: :marked_chapters},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert append.marked_positions_ms == [100]
      assert append.playlist_id == @playlist_id
      assert append.owner_user_id == @owner_user_id
      assert [job] = append_jobs(append.id)
      assert job.args == %{"append_id" => append.id}
    end

    test "marked acceptance without marks refuses before target reads", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      assert {:error, error} =
               Yoto.accept_append(
                 fixture.ready.id,
                 @playlist_id,
                 %{segmentation: :marked_chapters},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert error_code(error) == :no_chapter_marks
      assert_no_append_write()
      refute_received {:provider_request, _request}
    end

    test "exposes only audiobook ID and playlist ID as ordinary inputs", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      action = Ash.Resource.Info.action(Append, :accept_append)
      public_arguments = Enum.filter(action.arguments, & &1.public?)

      assert action.accept == []
      assert Enum.map(public_arguments, & &1.name) == [:audiobook_id, :playlist_id, :segmentation]

      assert {:error, error} =
               Yoto.accept_append(
                 fixture.ready.id,
                 @playlist_id,
                 %{
                   status: :failed,
                   failure_code: :upload_failed,
                   playlist_title: "caller-controlled"
                 },
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert %Ash.Error.Invalid{} = error
      assert append_count() == 0
    end

    test "refuses a missing target without a write", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.list_mine_response([]),
          ProviderStub.get_card_not_found_response()
        ])
      )

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :target_missing
      assert_no_append_write()
    end

    test "refuses a foreign target absent from the owned listing", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.list_mine_response([]),
          ProviderStub.get_card_response(valid_card())
        ])
      )

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :target_foreign
      assert_no_append_write()
    end

    test "refuses a forbidden target detail", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
          ProviderStub.get_card_forbidden_response()
        ])
      )

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :target_foreign
      assert_no_append_write()
    end

    test "refuses a deleted target", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      deleted_card = Map.put(valid_card(), "deleted", true)

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
          ProviderStub.get_card_response(deleted_card)
        ])
      )

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :target_deleted
      assert_no_append_write()
    end

    test "refuses without connection", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) in [:not_connected, :reconnect_required]
      assert_no_append_write()
    end

    test "refuses when connection lacks user:content:view scope", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()

      # Simulate a pre-upgrade connection: valid tokens, but the scopes
      # predate the user:content:view requirement.
      Repo.query!("UPDATE yoto_connection SET scopes = ARRAY['user:content:manage', 'offline_access'] WHERE slot = 1")

      stub_target_valid()

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :reconnect_required
      assert_no_append_write()

      # The grant is proven locally before any provider read: a missing
      # grant never reaches the detail read that would answer as foreign.
      refute_received {:provider_request, _request}
    end

    test "duplicate acceptance for the same pair is refused without another row or job", %{
      root: root
    } do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, append} = accept(fixture, @playlist_id)

      # Second attempt: needs a fresh provider stub since the first consumed its responses.
      stub_target_valid()

      assert {:error, error} = accept(fixture, @playlist_id)
      assert error_code(error) == :duplicate
      assert append_count() == 1
      assert append_job_total(append.id) == 1
    end

    test "a settled pair accepts a deliberate new request", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, first} = accept(fixture, @playlist_id)

      # The first append settles: the pair index covers only unsettled rows,
      # so a deliberate new request for the same pair is a fresh operation,
      # never a duplicate.
      {:ok, claimed} = Yoto.claim_append_write(first)
      {:ok, _settled} = Yoto.complete_append(claimed)

      stub_target_valid()

      assert {:ok, second} = accept(fixture, @playlist_id)
      assert second.id != first.id
      assert second.status == :pending
      assert append_count() == 2
    end

    test "the same book can go to a second playlist", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, first} = accept(fixture, @playlist_id)

      other_playlist = "zz999"
      other_card = Map.merge(valid_card(), %{"cardId" => other_playlist, "title" => "Other"})

      Req.Test.stub(
        self(),
        ProviderStub.plug(self(), [
          ProviderStub.list_mine_response([
            {@playlist_id, @playlist_title},
            {other_playlist, "Other"}
          ]),
          ProviderStub.get_card_response(other_card)
        ])
      )

      assert {:ok, second} = accept(fixture, other_playlist)
      assert second.id != first.id
      assert second.playlist_id == other_playlist
      assert append_count() == 2
    end

    test "a refused job insertion rolls acceptance back", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      Repo.query!(
        "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_appends CHECK (worker <> 'SoundShelf.Yoto.AppendWorker') NOT VALID"
      )

      log =
        capture_log(fn ->
          assert_raise Ash.Error.Unknown, ~r/blocked_appends/, fn ->
            accept(fixture, @playlist_id)
          end
        end)

      refute log =~ "append_enqueue_failed"
      refute log =~ "blocked_appends"
      assert_no_append_write()
    end

    test "freezes the provider owner identity at acceptance time", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, append} = accept(fixture, @playlist_id)
      assert append.owner_user_id == @owner_user_id
    end
  end

  describe "record_append_evidence" do
    test "refuses a row that is no longer appending", %{root: root} do
      fixture = DeliveryFixture.ready_audiobook(root)
      DeliveryFixture.connect()
      stub_target_valid()

      assert {:ok, append} = accept(fixture, @playlist_id)
      {:ok, claimed} = Yoto.claim_append_write(append)
      {:ok, unconfirmed} = Yoto.mark_append_unconfirmed(claimed)

      assert {:error, _not_appending} =
               Yoto.record_append_evidence(unconfirmed, %{
                 claim_chapter_key: "02",
                 claim_track_reference: "yoto:#evidence",
                 claim_digest: String.duplicate("0", 64)
               })

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed
      assert persisted.claim_chapter_key == nil
    end
  end

  # -- Provider fixtures --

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
                "overlayLabel" => "1",
                "display" => nil,
                "ambient" => nil
              }
            ],
            "display" => %{"icon16x16" => nil},
            "duration" => 60,
            "fileSize" => 480_000,
            "availableFrom" => nil,
            "ambient" => nil
          }
        ],
        "playbackType" => "linear",
        "config" => %{"resumeTimeout" => 2_592_000}
      },
      "metadata" => %{
        "cover" => %{"imageL" => "https://card-content.example.test/cover"},
        "media" => %{"duration" => 60, "fileSize" => 480_000}
      },
      "createdAt" => "2026-12-21T19:53:05.879Z",
      "updatedAt" => "2026-12-21T19:53:06.028Z"
    }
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

  # -- Helpers --

  defp accept(fixture, playlist_id) do
    Yoto.accept_append(fixture.ready.id, playlist_id, private_arguments: %{storage_root: fixture.storage_root})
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

  defp append_count, do: Repo.aggregate(Append, :count)

  defp assert_no_append_write do
    assert append_count() == 0
    assert append_worker_job_count() == 0
  end

  defp append_worker_job_count do
    query = from(job in Oban.Job, where: job.worker == ^@worker, select: count(job.id))
    Repo.one(query)
  end

  defp append_jobs(append_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker,
        where: fragment("?->>?", job.args, "append_id") == ^append_id,
        order_by: [desc: job.id]
      )

    Repo.all(query)
  end

  defp append_job_total(append_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker,
        where: fragment("?->>?", job.args, "append_id") == ^append_id,
        select: count()
      )

    Repo.one(query)
  end
end
