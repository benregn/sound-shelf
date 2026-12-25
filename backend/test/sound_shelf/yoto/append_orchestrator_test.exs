defmodule SoundShelf.Yoto.AppendOrchestratorTest do
  @moduledoc """
  Crash, replay, verification and target-hold coverage of the append
  orchestrator against a controlled HTTP provider.

  Every test uses the controlled provider boundary. No real network
  traffic occurs. Playlist-update POST counts are exact: a write the
  provider never recorded cannot exist, and one it recorded was written.
  """

  use SoundShelf.DataCase, async: false

  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Audio
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Append.Changes.VerifyRecovery
  alias SoundShelf.Yoto.Append.Projection
  alias SoundShelf.Yoto.AppendOrchestrator
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.ProviderStub

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @playlist_id "hyR7v"
  @playlist_title "Bedtime Stories"
  @owner_user_id "auth0|owner-123"
  @other_playlist_id "3JJ14"
  @transcoded_hash "ZCLKqoOhYCsXwwANZyIoaKSPHO8np9ohLD36dtGfjQE"
  @track_reference "yoto:#" <> @transcoded_hash

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({SoundShelf.Yoto.TokenClient, :req_test_options}, plug: {Req.Test, self()})

    {:ok, root: root}
  end

  describe "successful append" do
    test "orchestrator runs the full flow without Oban mechanics", %{root: root} do
      {_fixture, append} = accepted_append(root)
      stub_provider(happy_responses())

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :appended
      assert persisted.failure_code == nil
      assert persisted.claim_chapter_key == "02"
      assert persisted.claim_track_reference == @track_reference
      assert is_binary(persisted.claim_digest)

      kinds = ProviderStub.provider_request_kinds(7)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "a marked append uploads ordered parts, writes one suffix and verifies it", %{root: root} do
      fixture = ready_fixture(root)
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
      ProviderStub.receive_provider_requests(2)

      stub_provider(marked_happy_responses())

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :appended
      assert persisted.claim_chapter_key == nil
      assert persisted.claim_track_reference == nil
      assert persisted.claim_suffix_count == 2
      assert is_binary(persisted.claim_suffix_digest)

      kinds = ProviderStub.provider_request_kinds(10)

      assert kinds == [
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update,
               :get_card
             ]
    end

    test "a marked append refreshes expired credentials immediately before its single write", %{
      root: root
    } do
      fixture = ready_fixture(root)
      DeliveryFixture.connect_expired()

      assert {:ok, _mark} =
               SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      stub_provider([
        {:token, {:json, 200, refreshed_token_response("rotated-access-one")}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(valid_card())
      ])

      assert {:ok, append} =
               Yoto.accept_append(
                 fixture.ready.id,
                 @playlist_id,
                 %{segmentation: :marked_chapters},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      ProviderStub.receive_provider_requests(3)

      expire_during_list = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")

        ProviderStub.send_json(conn, 200, %{
          "cards" => [%{"cardId" => @playlist_id, "title" => @playlist_title}]
        })
      end

      expire_during_detail = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        ProviderStub.send_json(conn, 200, %{"card" => valid_card()})
      end

      expire_during_update = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        ProviderStub.send_json(conn, 200, %{"card" => %{"cardId" => @playlist_id}})
      end

      expire_during_pending_poll = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        ProviderStub.send_json(conn, 200, %{})
      end

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, expire_during_pending_poll},
        {:token, {:json, 200, refreshed_token_response("rotated-access-media")}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        {:list_mine, expire_during_list},
        {:token, {:json, 200, refreshed_token_response("rotated-access-detail")}},
        {:get_card, expire_during_detail},
        {:token, {:json, 200, refreshed_token_response("rotated-access-two")}},
        {:update, expire_during_update},
        {:token, {:json, 200, refreshed_token_response("rotated-access-verify")}},
        ProviderStub.get_card_response(marked_updated_card())
      ])

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      requests = ProviderStub.receive_provider_requests(15)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :token,
               :poll,
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :token,
               :get_card,
               :token,
               :update,
               :token,
               :get_card
             ]

      assert Enum.at(requests, 0).authorization == "Bearer rotated-access-one"
      assert Enum.at(requests, 2).authorization == "Bearer rotated-access-one"
      assert Enum.at(requests, 4).authorization == "Bearer rotated-access-media"
      assert Enum.at(requests, 5).authorization == "Bearer rotated-access-media"
      assert Enum.at(requests, 8).authorization == "Bearer rotated-access-media"
      assert Enum.at(requests, 10).authorization == "Bearer rotated-access-detail"

      update = Enum.find(requests, &(&1.kind == :update))
      assert update.authorization == "Bearer rotated-access-two"
      assert List.last(requests).authorization == "Bearer rotated-access-verify"

      put_requests = Enum.filter(requests, &(&1.kind == :put))
      assert Enum.all?(put_requests, &is_nil(&1.authorization))
    end

    test "a failed final marked append refresh writes nothing and settles safely", %{root: root} do
      fixture = ready_fixture(root)
      DeliveryFixture.connect_expired()

      assert {:ok, _mark} =
               SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      stub_provider([
        {:token, {:json, 200, refreshed_token_response("rotated-access-one")}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(valid_card())
      ])

      assert {:ok, append} =
               Yoto.accept_append(
                 fixture.ready.id,
                 @playlist_id,
                 %{segmentation: :marked_chapters},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      ProviderStub.receive_provider_requests(3)

      expire_during_detail = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        ProviderStub.send_json(conn, 200, %{"card" => valid_card()})
      end

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        {:get_card, expire_during_detail},
        {:token, {:json, 400, %{"error" => "invalid_grant"}}}
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :reconnect_required
      assert Yoto.current_connection!().reconnect_required

      requests = ProviderStub.receive_provider_requests(9)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :token
             ]

      refute Enum.any?(requests, &(&1.kind in [:create, :update]))
    end

    test "drains the real job through the queue", %{root: root} do
      {_fixture, append} = accepted_append(root)
      stub_provider(happy_responses())

      assert %{success: 1, failure: 0} = drain_yoto()

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :appended
    end

    test "checksum reuse skips PUT but still writes and verifies", %{root: root} do
      {_fixture, append} = accepted_append(root)
      stub_provider(happy_reuse_responses())

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      kinds = ProviderStub.provider_request_kinds(6)
      assert kinds == [:upload_url, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "a non-pending append is a no-op", %{root: root} do
      {_fixture, append} = accepted_append(root)
      stub_provider(happy_responses())
      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended
      ProviderStub.receive_provider_requests(7)

      # Running again on the settled append sends nothing.
      assert :ok = AppendOrchestrator.run(append.id)
      refute_received {:provider_request, _request}
    end
  end

  describe "over-hour append" do
    test "an over-hour book appends to a target that already holds an over-hour track", %{
      root: root
    } do
      fixture = ready_fixture(root)
      master_path = Path.join(fixture.storage_root, fixture.master_path)

      # The real over-hour master is in place before acceptance: every
      # eligibility read probes these exact bytes.
      long_audio = MediaFixtures.looped_mp3(root, 3_660)
      File.cp!(long_audio, master_path)
      File.chmod!(master_path, 0o600)

      assert {:ok, probed} = Audio.probe(master_path)
      assert probed.duration > 3_600
      assert File.stat!(master_path).size <= 100_000_000

      # The target already carries a 7,200-second track under the byte
      # ceiling: over-hour content is ordinary on both sides of the
      # addition, and the total stays below five conservative hours.
      long_target =
        update_in(valid_card(), ["content", "chapters"], fn [chapter] ->
          [track] = chapter["tracks"]
          [%{chapter | "tracks" => [%{track | "duration" => 7_200}]}]
        end)

      DeliveryFixture.connect()
      stub_target_valid(long_target)

      assert {:ok, append} =
               Yoto.accept_append(fixture.ready.id, @playlist_id,
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      # Drain the acceptance-time provider reads.
      ProviderStub.receive_provider_requests(2)

      checksum_before = :crypto.hash(:sha256, File.read!(master_path))

      transcode = transcode_info(%{"duration" => 3_660.5})
      read_back = updated_card_with(long_target, 3_660.5)

      stub_provider(
        pre_write_responses(long_target, transcode) ++
          [ProviderStub.update_response(), ProviderStub.get_card_response(read_back)]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :appended
      assert persisted.failure_code == nil

      requests = ProviderStub.receive_provider_requests(7)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update,
               :get_card
             ]

      update = Enum.find(requests, &(&1.kind == :update))
      assert update.json["cardId"] == @playlist_id
      chapters = update.json["content"]["chapters"]
      assert Enum.map(chapters, & &1["key"]) == ["01", "02"]
      assert hd(chapters) == hd(long_target["content"]["chapters"])
      [new_track] = chapters |> List.last() |> Map.get("tracks")
      assert new_track["duration"] == 3_660.5
      assert new_track["trackUrl"] == @track_reference
      refute_received {:provider_request, _request}

      assert :crypto.hash(:sha256, File.read!(master_path)) == checksum_before
    end
  end

  describe "pre-write failure" do
    test "master upload failure fails the append with zero update POSTs", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider([
        {:upload_url, {:transport, :econnrefused}}
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed
      assert persisted.claim_chapter_key == nil

      ProviderStub.receive_provider_requests(1)
      refute_received {:provider_request, %{kind: :update}}
    end

    test "transcode failure fails the append with zero update POSTs", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, %{"transcode" => %{"error" => "bad audio"}}}}
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :transcode_failed

      ProviderStub.receive_provider_requests(3)
      refute_received {:provider_request, %{kind: :update}}
    end

    test "a master replaced by corrupt bytes after acceptance fails before upload", %{
      root: root
    } do
      {fixture, append} = accepted_append(root)

      # Acceptance validated the original short master. The worker must probe
      # the exact stable view it uploads, not trust that acceptance-time read.
      master_path = Path.join(fixture.storage_root, fixture.master_path)
      File.write!(master_path, "these bytes are not an mp3 stream")
      File.chmod!(master_path, 0o600)

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :invalid_media

      refute_received {:provider_request, _request}
    end

    test "target missing pre-write refuses with zero update POSTs", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([]),
        ProviderStub.get_card_not_found_response()
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_missing

      ProviderStub.receive_provider_requests(5)
      refute_received {:provider_request, %{kind: :update}}
    end

    test "target foreign pre-write refuses with zero update POSTs", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([]),
        ProviderStub.get_card_forbidden_response()
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_foreign

      ProviderStub.receive_provider_requests(5)
      refute_received {:provider_request, %{kind: :update}}
    end

    test "target owner changed refuses with zero update POSTs", %{root: root} do
      {_fixture, append} = accepted_append(root)

      changed_card = Map.put(valid_card(), "userId", "auth0|different-owner")

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(changed_card)
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_owner_changed

      ProviderStub.receive_provider_requests(5)
      refute_received {:provider_request, %{kind: :update}}
    end
  end

  describe "refusal classes write nothing" do
    test "a full target is refused with exactly zero writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      # Five track occurrences just under the per-track byte ceiling:
      # together with the new track they cross the inclusive 500MB
      # aggregate ceiling, so the candidate is target_full.
      overfull =
        put_in(valid_card(), ["content", "chapters"], [multi_track_chapter(99_900_000, 5)])

      stub_provider(pre_write_responses(overfull))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_full
      assert_zero_write()
    end

    test "a deleted target is refused with exactly zero writes", %{root: root} do
      {_fixture, append} = accepted_append(root)
      deleted = Map.put(valid_card(), "deleted", true)

      stub_provider(pre_write_responses(deleted))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_deleted
      assert_zero_write()
    end

    test "an unpreservable target shape is refused with exactly zero writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      shaped =
        update_in(valid_card(), ["content", "chapters"], fn [chapter] ->
          [track] = chapter["tracks"]

          [
            %{
              chapter
              | "tracks" => [%{track | "trackUrl" => "https://signed.example.test/track"}]
            }
          ]
        end)

      stub_provider(pre_write_responses(shaped))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_shape
      assert_zero_write()
    end

    test "an unmeasurable target is refused with exactly zero writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      unmeasurable =
        update_in(valid_card(), ["content", "chapters"], fn [chapter] ->
          [track] = chapter["tracks"]
          [%{chapter | "tracks" => [Map.delete(track, "duration")]}]
        end)

      stub_provider(pre_write_responses(unmeasurable))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_unmeasurable
      assert_zero_write()
    end
  end

  describe "capacity write boundary" do
    test "exactly one hundred track occurrences fits and writes", %{root: root} do
      {_fixture, append} = accepted_append(root)
      card = 99 |> repeated_track_specs() |> track_occurrences() |> card_with_tracks()

      stub_provider(successful_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      kinds = ProviderStub.provider_request_kinds(7)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "one track occurrence over one hundred is refused with zero writes", %{root: root} do
      {_fixture, append} = accepted_append(root)
      card = 100 |> repeated_track_specs() |> track_occurrences() |> card_with_tracks()

      stub_provider(pre_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_full
      assert_zero_write()
    end

    test "exactly the playlist duration ceiling fits and writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      # Integral provider durations count with a +1 second conservative upper
      # bound; the non-integral last occurrence is exact. Together with the
      # 59.5-second new track the candidate is exactly 18,000 seconds.
      card =
        [
          {3_587, 480_000},
          {3_587, 480_000},
          {3_587, 480_000},
          {3_587, 480_000},
          {3_588.5, 480_000}
        ]
        |> track_occurrences()
        |> card_with_tracks()

      stub_provider(successful_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      kinds = ProviderStub.provider_request_kinds(7)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "one conservative second over the playlist duration ceiling writes nothing", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)

      card =
        [
          {3_587, 480_000},
          {3_587, 480_000},
          {3_587, 480_000},
          {3_587, 480_000},
          {3_589.5, 480_000}
        ]
        |> track_occurrences()
        |> card_with_tracks()

      stub_provider(pre_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_full
      assert_zero_write()
    end

    test "exactly the playlist byte ceiling fits and writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      card =
        [
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 98_464_000}
        ]
        |> track_occurrences()
        |> card_with_tracks()

      stub_provider(successful_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      kinds = ProviderStub.provider_request_kinds(7)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "one byte over the playlist byte ceiling writes nothing", %{root: root} do
      {_fixture, append} = accepted_append(root)

      card =
        [
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 100_000_000},
          {60, 98_464_001}
        ]
        |> track_occurrences()
        |> card_with_tracks()

      stub_provider(pre_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_full
      assert_zero_write()
    end

    test "an existing track one byte over the per-track ceiling is unsupported", %{root: root} do
      {_fixture, append} = accepted_append(root)
      card = [{60, 100_000_001}] |> track_occurrences() |> card_with_tracks()

      stub_provider(pre_write_responses(card))

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :refused
      assert persisted.failure_code == :target_unsupported
      assert_zero_write()
    end

    test "a returned track exactly at the per-track byte ceiling fits and writes", %{root: root} do
      {_fixture, append} = accepted_append(root)
      transcode = transcode_info(%{"fileSize" => 100_000_000})

      stub_provider(successful_write_responses(valid_card(), transcode))

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :appended

      kinds = ProviderStub.provider_request_kinds(7)
      assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card, :update, :get_card]
    end

    test "a zero-duration returned track is invalid and writes nothing", %{root: root} do
      {_fixture, append} = accepted_append(root)
      invalid_transcode = transcode_info(%{"duration" => 0})

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, invalid_transcode}}
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :transcode_failed

      ProviderStub.receive_provider_requests(3)
      refute_received {:provider_request, %{kind: :update}}
    end

    test "an over-ceiling returned track size is invalid and writes nothing", %{root: root} do
      {_fixture, append} = accepted_append(root)
      invalid_transcode = transcode_info(%{"fileSize" => 100_000_001})

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, invalid_transcode}}
      ])

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :transcode_failed

      ProviderStub.receive_provider_requests(3)
      refute_received {:provider_request, %{kind: :update}}
    end
  end

  describe "capacity arithmetic boundary" do
    test "a huge returned transcode against a fractional existing track settles target_full", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)

      # The JSON number 10^400 travels the controlled HTTP boundary as a
      # number. Without bounded capacity arithmetic the mixed addition with
      # the fractional 1.5-second existing track would raise before any
      # comparison.
      huge = Integer.pow(10, 400)
      fractional_target = [{1.5, 480_000}] |> track_occurrences() |> card_with_tracks()
      transcode = transcode_info(%{"duration" => huge})

      stub_provider(pre_write_responses(fractional_target, transcode))

      assert :ok = AppendOrchestrator.run(append.id)
      assert_target_full_settlement(append)
    end

    test "a huge existing track measurable at acceptance settles target_full", %{root: root} do
      huge = Integer.pow(10, 400)
      huge_target = [{1.5, 480_000}, {huge, 480_000}] |> track_occurrences() |> card_with_tracks()

      fixture = ready_fixture(root)
      DeliveryFixture.connect()
      stub_target_valid(huge_target)

      # The huge target still measures — saturation is not a refusal — so
      # acceptance queues its job as usual.
      assert {:ok, append} =
               Yoto.accept_append(fixture.ready.id, @playlist_id,
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      # Drain the acceptance-time provider reads.
      ProviderStub.receive_provider_requests(2)

      stub_provider(pre_write_responses(huge_target))

      assert :ok = AppendOrchestrator.run(append.id)
      assert_target_full_settlement(append)
    end

    test "a huge track first appearing in the final pre-write read settles target_full", %{
      root: root
    } do
      # Acceptance reads the ordinary valid target; the huge track is only
      # present in the final pre-write read inside the hold.
      {_fixture, append} = accepted_append(root)

      huge = Integer.pow(10, 400)
      huge_target = [{1.5, 480_000}, {huge, 480_000}] |> track_occurrences() |> card_with_tracks()

      stub_provider(pre_write_responses(huge_target))

      assert :ok = AppendOrchestrator.run(append.id)
      assert_target_full_settlement(append)
    end
  end

  describe "post-claim write outcomes" do
    test "every 4xx write outcome is unconfirmed, never refused", %{root: root} do
      {_fixture, append} = accepted_append(root)

      # Even a validated 400 is no proof the write did not and will not
      # apply: an intermediary can produce the same status. The post-claim
      # contract admits no refusal — the row is unconfirmed and the target
      # hold is retained.
      stub_provider(
        pre_write_responses() ++
          [ProviderStub.update_rejected_response()]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed
      assert persisted.failure_code == nil

      requests = ProviderStub.receive_provider_requests(6)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update
             ]
    end

    test "ambiguous write outcome becomes unconfirmed", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed
      assert persisted.failure_code == nil
      assert persisted.claim_chapter_key == "02"

      requests = ProviderStub.receive_provider_requests(6)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update
             ]
    end

    test "transport failure on write becomes unconfirmed", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:transport, :timeout}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed

      requests = ProviderStub.receive_provider_requests(6)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update
             ]
    end

    test "no second write is ever sent after unconfirmed", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      # Re-running the orchestrator on the unconfirmed append is a no-op.
      assert :ok = AppendOrchestrator.run(append.id)
      refute_received {:provider_request, _request}
    end
  end

  describe "verification" do
    test "verification lag then consistency succeeds", %{root: root} do
      {_fixture, append} = accepted_append(root)
      Process.put({AppendOrchestrator, :sleep}, fn _ms -> :ok end)

      stale_card = valid_card()

      stub_provider(
        pre_write_responses() ++
          [
            ProviderStub.update_response(),
            ProviderStub.get_card_response(stale_card),
            ProviderStub.get_card_response(stale_card),
            ProviderStub.get_card_response(updated_card())
          ]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :appended

      requests = ProviderStub.receive_provider_requests(9)
      kinds = Enum.map(requests, & &1.kind)

      assert kinds == [
               :upload_url,
               :put,
               :poll,
               :list_mine,
               :get_card,
               :update,
               :get_card,
               :get_card,
               :get_card
             ]
    end

    test "verification mismatch becomes unconfirmed", %{root: root} do
      {_fixture, append} = accepted_append(root)
      Process.put({AppendOrchestrator, :sleep}, fn _ms -> :ok end)

      damaged_card = damage_first_chapter(updated_card())

      stub_provider(
        pre_write_responses() ++
          [
            ProviderStub.update_response(),
            ProviderStub.get_card_response(damaged_card)
          ]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed

      # A mismatch is final, not lag: one verification read suffices.
      ProviderStub.receive_provider_requests(7)
    end
  end

  describe "write serialization" do
    test "a second book appends after the first with fresh reads inside the hold", %{root: root} do
      {_fixture, first} = accepted_append(root)
      {_second_fixture, second} = accepted_second_append(root, first)

      # The first append completes: its chapter lands as "02".
      stub_provider(happy_responses())
      assert :ok = AppendOrchestrator.run(first.id)
      assert Yoto.get_append!(first.id).status == :appended
      first_requests = ProviderStub.receive_provider_requests(7)
      first_update = Enum.find(first_requests, &(&1.kind == :update))
      first_keys = Enum.map(first_update.json["content"]["chapters"], & &1["key"])
      assert first_keys == ["01", "02"]

      # The second append runs after the first settled. Its pre-write read
      # inside the target hold sees the post-first card — never the stale
      # acceptance-time one — so its write preserves both earlier chapters.
      after_first = after_first_card()
      after_second = after_second_card()

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(after_first),
        ProviderStub.update_response(),
        ProviderStub.get_card_response(after_second)
      ])

      assert :ok = AppendOrchestrator.run(second.id)
      assert Yoto.get_append!(second.id).status == :appended

      second_requests = ProviderStub.receive_provider_requests(7)
      second_update = Enum.find(second_requests, &(&1.kind == :update))
      keys = Enum.map(second_update.json["content"]["chapters"], & &1["key"])
      assert keys == ["01", "02", "03"]
    end

    test "a hold appearing mid-flow snoozes the claim without writing", %{root: root} do
      {_fixture, first} = accepted_append(root)
      {_second_fixture, second} = accepted_second_append(root, first)

      # The target is free when the first append starts, but the second
      # append's executor claims it during the first one's upload — the
      # race the durable claim exists for. The claim conflict must snooze,
      # never write a stale projection.
      claim_during_upload = fn conn ->
        {:ok, _claimed} = Yoto.claim_append_write(second)

        ProviderStub.send_json(conn, 200, %{
          "upload" => %{
            "uploadId" => ProviderStub.upload_id(),
            "uploadUrl" => ProviderStub.signed_url()
          }
        })
      end

      stub_provider([
        {:upload_url, claim_during_upload},
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}}
      ])

      assert {:snooze, seconds} = AppendOrchestrator.run(first.id)
      assert seconds > 0

      # The first append never wrote and stays pending with its job active.
      persisted = Yoto.get_append!(first.id)
      assert persisted.status == :pending
      refute_received {:provider_request, %{kind: :update}}
    end
  end

  describe "evidence guard" do
    test "a row leaving appending before its evidence commit never writes", %{root: root} do
      {_fixture, append} = accepted_append(root)

      # The row leaves appending after the claim but before the evidence
      # commit. Even though the racer settled it conservatively, the write
      # boundary must stop: no playlist write may be sent from a row that is
      # no longer appending.
      settle_during_detail = fn conn ->
        current = Yoto.get_append!(append.id)
        assert current.status == :appending
        {:ok, _unconfirmed} = Yoto.mark_append_unconfirmed(current)

        ProviderStub.send_json(conn, 200, %{"card" => valid_card()})
      end

      stub_provider([
        ProviderStub.upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ProviderStub.ready_transcode()}},
        ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
        {:get_card, settle_during_detail}
      ])

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed

      requests = ProviderStub.receive_provider_requests(5)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :list_mine, :get_card]
      refute_received {:provider_request, %{kind: :update}}
    end
  end

  describe "target hold" do
    test "snoozes when another append holds the same target", %{root: root} do
      {_fixture, first} = accepted_append(root)
      {second_fixture, _second} = accepted_second_append(root, first)

      # Manually claim the first append to simulate an in-progress write.
      {:ok, claimed} = Yoto.claim_append_write(first)

      assert claimed.status == :appending

      # The second append for the same playlist snoozes.
      second_append = Repo.get_by!(SoundShelf.Yoto.Append, audiobook_id: second_fixture.ready.id)
      assert {:snooze, seconds} = AppendOrchestrator.run(second_append.id)
      assert seconds > 0

      # No requests were made for the second append.
      refute_received {:provider_request, %{kind: :update}}
    end

    test "unrelated target proceeds despite hold on another target", %{root: root} do
      {_fixture, first} = accepted_append(root)

      # Claim the first append.
      {:ok, _claimed} = Yoto.claim_append_write(first)

      # Accept an append to a different playlist.
      other_fixture = ready_fixture(root)
      stub_other_target_valid()

      assert {:ok, other_append} =
               Yoto.accept_append(other_fixture.ready.id, @other_playlist_id,
                 private_arguments: %{storage_root: other_fixture.storage_root}
               )

      # Drain the acceptance-time provider reads.
      ProviderStub.receive_provider_requests(2)

      # The unrelated target proceeds despite the hold.
      stub_provider(happy_responses(@other_playlist_id))
      assert :ok = AppendOrchestrator.run(other_append.id)
      assert Yoto.get_append!(other_append.id).status == :appended
    end
  end

  describe "marked verification evidence" do
    test "a changed marked track title stays unconfirmed and never writes again", %{root: root} do
      {_fixture, append} = accepted_marked_append(root)

      stub_provider(
        marked_pre_write_responses() ++
          [
            ProviderStub.update_response(),
            ProviderStub.get_card_response(marked_updated_card_with_changed_track_title())
          ]
      )

      assert :ok = AppendOrchestrator.run(append.id)

      persisted = Yoto.get_append!(append.id)
      assert persisted.status == :unconfirmed

      requests = ProviderStub.receive_provider_requests(10)
      assert Enum.count(requests, &(&1.kind == :update)) == 1

      assert :ok = AppendOrchestrator.run(append.id)
      refute_received {:provider_request, _request}
    end
  end

  describe "operator recovery" do
    setup do
      Process.put({VerifyRecovery, :sleep}, &send(self(), {:recovery_settle_delay, &1}))

      :ok
    end

    test "confirm applied settles an unconfirmed append", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)
      stub_provider([ProviderStub.get_card_response(updated_card())])

      assert {:ok, settled} = Yoto.confirm_append_applied(unconfirmed)
      assert settled.status == :appended
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "confirm applied refuses a canonical playlist without the addition", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)
      stub_provider([ProviderStub.get_card_response(valid_card())])

      assert {:error, _not_applied} = Yoto.confirm_append_applied(unconfirmed)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "confirm not-applied settles an unconfirmed append as failed", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)

      stub_provider([
        ProviderStub.get_card_response(valid_card()),
        ProviderStub.get_card_response(valid_card())
      ])

      assert {:ok, settled} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert settled.status == :failed
      assert ProviderStub.provider_request_kinds(2) == [:get_card, :get_card]
      assert_received {:recovery_settle_delay, 60_000}
    end

    test "confirm not-applied resolves an existing addition as applied", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)
      stub_provider([ProviderStub.get_card_response(updated_card())])

      assert {:ok, settled} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert settled.status == :appended
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
      refute_received {:recovery_settle_delay, _milliseconds}
    end

    test "confirm not-applied resolves a delayed addition on the second read as applied", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)

      stub_provider([
        ProviderStub.get_card_response(valid_card()),
        ProviderStub.get_card_response(updated_card())
      ])

      assert {:ok, settled} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert settled.status == :appended
      assert ProviderStub.provider_request_kinds(2) == [:get_card, :get_card]
      assert_received {:recovery_settle_delay, 60_000}
    end

    test "confirm applied refuses when the addition exists but prior content changed", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)
      contradictory = valid_card() |> edit_first_chapter() |> updated_card()
      stub_provider([ProviderStub.get_card_response(contradictory)])

      assert {:error, _inconclusive} = Yoto.confirm_append_applied(unconfirmed)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "confirm not-applied refuses when prior content changed without the addition", %{
      root: root
    } do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)
      contradictory = edit_first_chapter(valid_card())
      stub_provider([ProviderStub.get_card_response(contradictory)])

      assert {:error, _inconclusive} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert Yoto.get_append!(append.id).status == :unconfirmed
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "operator recovery refuses a canonical target owned by another identity", %{root: root} do
      {_fixture, append} = accepted_append(root)
      unconfirmed = unconfirmed_with_evidence(append)
      foreign_card = Map.put(valid_card(), "userId", "auth0|someone-else")
      stub_provider([ProviderStub.get_card_response(foreign_card)])

      assert {:error, _foreign} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert Yoto.get_append!(append.id).status == :unconfirmed
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "operator recovery refuses incomplete claim evidence", %{root: root} do
      {_fixture, append} = accepted_append(root)
      {:ok, claimed} = Yoto.claim_append_write(append)
      {:ok, unconfirmed} = Yoto.mark_append_unconfirmed(claimed)
      stub_provider([ProviderStub.get_card_response(valid_card())])

      assert {:error, _incomplete} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert Yoto.get_append!(append.id).status == :unconfirmed
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "marked recovery settles an applied suffix as appended", %{root: root} do
      {_fixture, append} = accepted_marked_append(root)

      stub_provider(
        marked_pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(9)

      unconfirmed = Yoto.get_append!(append.id)
      stub_provider([ProviderStub.get_card_response(marked_updated_card())])

      assert {:ok, settled} = Yoto.confirm_append_applied(unconfirmed)
      assert settled.status == :appended
      assert ProviderStub.provider_request_kinds(1) == [:get_card]
    end

    test "marked recovery resolves a delayed complete suffix on the second absence read", %{
      root: root
    } do
      {_fixture, append} = accepted_marked_append(root)

      stub_provider(
        marked_pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(9)

      unconfirmed = Yoto.get_append!(append.id)

      stub_provider([
        ProviderStub.get_card_response(valid_card()),
        ProviderStub.get_card_response(marked_updated_card())
      ])

      assert {:ok, settled} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert settled.status == :appended
      assert ProviderStub.provider_request_kinds(2) == [:get_card, :get_card]
      assert_received {:recovery_settle_delay, 60_000}
    end

    test "marked recovery refuses partial, reordered and title-altered suffixes", %{root: root} do
      shapes = [
        {"mkA01", partial_marked_card()},
        {"mkB02", reordered_marked_card()},
        {"mkC03", marked_updated_card_with_changed_track_title()}
      ]

      for {playlist_id, shape} <- shapes do
        {_fixture, append} = accepted_marked_append(root, playlist_id)

        stub_provider(
          marked_pre_write_responses(playlist_id) ++
            [{:update, {:empty, 500}}]
        )

        assert :ok = AppendOrchestrator.run(append.id)
        assert Yoto.get_append!(append.id).status == :unconfirmed
        ProviderStub.receive_provider_requests(9)

        unconfirmed = Yoto.get_append!(append.id)
        shape = Map.put(shape, "cardId", playlist_id)
        stub_provider([ProviderStub.get_card_response(shape)])

        assert {:error, _inconclusive} = Yoto.confirm_append_applied(unconfirmed)
        assert Yoto.get_append!(append.id).status == :unconfirmed
        assert ProviderStub.provider_request_kinds(1) == [:get_card]
      end
    end

    test "marked recovery requires the unchanged target before settling not-applied", %{
      root: root
    } do
      {_fixture, append} = accepted_marked_append(root)

      stub_provider(
        marked_pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(9)

      unconfirmed = Yoto.get_append!(append.id)

      stub_provider([
        ProviderStub.get_card_response(valid_card()),
        ProviderStub.get_card_response(valid_card())
      ])

      assert {:ok, settled} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: true})

      assert settled.status == :failed
      assert ProviderStub.provider_request_kinds(2) == [:get_card, :get_card]
      assert_received {:recovery_settle_delay, 60_000}
    end

    test "operator recovery cannot release a live appending row", %{root: root} do
      {_fixture, append} = accepted_append(root)
      {:ok, claimed} = Yoto.claim_append_write(append)

      assert {:error, _applied} = Yoto.confirm_append_applied(claimed)

      assert {:error, _not_applied} =
               Yoto.confirm_append_not_applied(claimed, %{confirm_not_applied: true})

      assert Yoto.get_append!(append.id).status == :appending
      refute_received {:provider_request, _request}
    end

    test "confirm not-applied requires explicit confirmation", %{root: root} do
      {_fixture, append} = accepted_append(root)

      stub_provider(
        pre_write_responses() ++
          [{:update, {:empty, 500}}]
      )

      assert :ok = AppendOrchestrator.run(append.id)
      assert Yoto.get_append!(append.id).status == :unconfirmed
      ProviderStub.receive_provider_requests(6)

      unconfirmed = Yoto.get_append!(append.id)

      assert {:error, _error} =
               Yoto.confirm_append_not_applied(unconfirmed, %{confirm_not_applied: false})

      refute_received {:provider_request, _request}
    end
  end

  # -- Fixtures --

  defp accepted_marked_append(root, playlist_id \\ @playlist_id) do
    fixture = ready_fixture(root)
    DeliveryFixture.connect()

    assert {:ok, _mark} =
             SoundShelf.Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
               private_arguments: %{storage_root: fixture.storage_root}
             )

    stub_target_valid(playlist_id)

    assert {:ok, append} =
             Yoto.accept_append(fixture.ready.id, playlist_id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: fixture.storage_root}
             )

    ProviderStub.receive_provider_requests(2)

    {fixture, append}
  end

  defp accepted_append(root) do
    fixture = ready_fixture(root)
    DeliveryFixture.connect()
    stub_target_valid()

    assert {:ok, append} =
             Yoto.accept_append(fixture.ready.id, @playlist_id,
               private_arguments: %{storage_root: fixture.storage_root}
             )

    # Drain the acceptance-time provider reads.
    ProviderStub.receive_provider_requests(2)

    {fixture, append}
  end

  defp unconfirmed_with_evidence(append) do
    {:ok, claimed} = Yoto.claim_append_write(append)
    {:ok, projection} = Projection.extract(valid_card())

    {:ok, evidenced} =
      Yoto.record_append_evidence(claimed, %{
        claim_chapter_key: "02",
        claim_track_reference: @track_reference,
        claim_digest: Projection.digest(projection)
      })

    {:ok, unconfirmed} = Yoto.mark_append_unconfirmed(evidenced)
    unconfirmed
  end

  # The master must live in the configured storage root so the orchestrator's
  # media pipeline can read it. Only the input staging uses the temp dir.
  defp ready_fixture(root) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "input-#{System.unique_integer([:positive])}")

    fixture =
      DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root, nil)

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    fixture
  end

  defp accepted_second_append(root, first_append) do
    second_fixture = ready_fixture(root)
    stub_target_valid()

    assert {:ok, second_append} =
             Yoto.accept_append(second_fixture.ready.id, @playlist_id,
               private_arguments: %{storage_root: second_fixture.storage_root}
             )

    # Drain the acceptance-time provider reads.
    ProviderStub.receive_provider_requests(2)

    # Suppress unused variable warning — the pair constraint means the second
    # append is only useful once the first settles.
    _unused = first_append

    {second_fixture, second_append}
  end

  defp successful_write_responses(card, transcode \\ ProviderStub.ready_transcode()) do
    updated = updated_card(card)

    pre_write_responses(card, transcode) ++
      [ProviderStub.update_response(), ProviderStub.get_card_response(updated)]
  end

  defp refreshed_token_response(access_token) do
    %{
      "access_token" => access_token,
      "refresh_token" => access_token <> "-refresh",
      "token_type" => "Bearer",
      "expires_in" => 3_600,
      "scope" => "user:content:manage user:content:view offline_access"
    }
  end

  # The controlled provider sequence for the media pipeline plus the
  # pre-write authorization reads.
  defp pre_write_responses(card \\ valid_card(), transcode \\ ProviderStub.ready_transcode()) do
    [
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, transcode}},
      ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
      ProviderStub.get_card_response(card)
    ]
  end

  defp marked_pre_write_responses(playlist_id \\ @playlist_id) do
    card = playlist_card(playlist_id)

    [
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.list_mine_response([{playlist_id, @playlist_title}]),
      ProviderStub.get_card_response(card)
    ]
  end

  defp happy_responses(playlist_id \\ @playlist_id) do
    card = if playlist_id == @playlist_id, do: valid_card(), else: other_valid_card()
    updated = if playlist_id == @playlist_id, do: updated_card(), else: other_updated_card()

    [
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.list_mine_response([{playlist_id, @playlist_title}]),
      ProviderStub.get_card_response(card),
      ProviderStub.update_response(),
      ProviderStub.get_card_response(updated)
    ]
  end

  defp marked_happy_responses do
    [
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
      ProviderStub.get_card_response(valid_card()),
      ProviderStub.update_response(),
      ProviderStub.get_card_response(marked_updated_card())
    ]
  end

  defp happy_reuse_responses do
    [
      ProviderStub.reuse_upload_url_response(),
      {:poll, {:json, 200, ProviderStub.ready_transcode()}},
      ProviderStub.list_mine_response([{@playlist_id, @playlist_title}]),
      ProviderStub.get_card_response(valid_card()),
      ProviderStub.update_response(),
      ProviderStub.get_card_response(updated_card())
    ]
  end

  # -- Card fixtures --

  defp valid_card do
    %{
      "cardId" => @playlist_id,
      "title" => @playlist_title,
      "userId" => @owner_user_id,
      "content" => %{
        "chapters" => [first_chapter()],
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

  # The post-write card: original chapters plus the appended chapter.
  # The appended chapter key is "02" because the original has one chapter
  # with key "01".
  defp updated_card, do: updated_card(valid_card())

  defp updated_card(card) do
    chapters = card["content"]["chapters"] ++ [appended_chapter()]
    put_in(card, ["content", "chapters"], chapters)
  end

  defp updated_card_with(card, duration) do
    chapters = card["content"]["chapters"] ++ [appended_chapter(duration)]
    put_in(card, ["content", "chapters"], chapters)
  end

  defp edit_first_chapter(card) do
    chapters =
      List.update_at(
        card["content"]["chapters"],
        0,
        &Map.put(&1, "title", "Edited outside SoundShelf")
      )

    put_in(card, ["content", "chapters"], chapters)
  end

  defp marked_updated_card do
    chapters =
      valid_card()["content"]["chapters"] ++
        [marked_chapter("02", "Introduction"), marked_chapter("03", "Chapter 1")]

    put_in(valid_card(), ["content", "chapters"], chapters)
  end

  defp partial_marked_card do
    chapters = valid_card()["content"]["chapters"] ++ [marked_chapter("02", "Introduction")]
    put_in(valid_card(), ["content", "chapters"], chapters)
  end

  defp reordered_marked_card do
    chapters =
      valid_card()["content"]["chapters"] ++
        [marked_chapter("03", "Chapter 1"), marked_chapter("02", "Introduction")]

    put_in(valid_card(), ["content", "chapters"], chapters)
  end

  defp marked_updated_card_with_changed_track_title do
    card = marked_updated_card()

    chapters =
      List.update_at(card["content"]["chapters"], 1, fn chapter ->
        [track] = chapter["tracks"]
        Map.put(chapter, "tracks", [Map.put(track, "title", "Changed outside SoundShelf")])
      end)

    put_in(card, ["content", "chapters"], chapters)
  end

  defp marked_chapter(key, title) do
    track = %{
      "key" => "01",
      "title" => title,
      "trackUrl" => @track_reference,
      "type" => "audio",
      "duration" => 59.5,
      "fileSize" => 1_536_000,
      "channels" => "stereo",
      "format" => "aac",
      "overlayLabel" => "1",
      "display" => nil,
      "ambient" => nil
    }

    %{
      "key" => key,
      "title" => title,
      "tracks" => [track],
      "display" => %{"icon16x16" => nil},
      "duration" => 59.5,
      "fileSize" => 1_536_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  defp first_chapter_track do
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
  end

  defp first_chapter do
    %{
      "key" => "01",
      "title" => "Chapter 01",
      "tracks" => [first_chapter_track()],
      "display" => %{"icon16x16" => nil},
      "duration" => 60,
      "fileSize" => 480_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  defp appended_chapter(duration \\ 59.5) do
    %{
      "key" => "02",
      "title" => "The Long Book",
      "tracks" => [
        %{
          "key" => "01",
          "title" => "The Long Book",
          "trackUrl" => @track_reference,
          "type" => "audio",
          "duration" => duration,
          "fileSize" => 1_536_000,
          "channels" => "stereo",
          "format" => "aac",
          "overlayLabel" => "1",
          "display" => nil,
          "ambient" => nil
        }
      ],
      "display" => %{"icon16x16" => nil},
      "duration" => duration,
      "fileSize" => 1_536_000,
      "availableFrom" => nil,
      "ambient" => nil
    }
  end

  defp card_with_tracks(tracks) do
    chapter = Map.put(first_chapter(), "tracks", tracks)
    put_in(valid_card(), ["content", "chapters"], [chapter])
  end

  defp repeated_track_specs(count, duration \\ 60, bytes \\ 480_000) do
    for _index <- 1..count, do: {duration, bytes}
  end

  defp track_occurrences(specs) do
    specs
    |> Enum.with_index(1)
    |> Enum.map(fn {{duration, bytes}, index} ->
      key = index |> Integer.to_string() |> String.pad_leading(2, "0")

      first_chapter_track()
      |> Map.put("key", key)
      |> Map.put("trackUrl", "yoto:#existing-#{key}")
      |> Map.put("duration", duration)
      |> Map.put("fileSize", bytes)
    end)
  end

  defp transcode_info(changes) do
    response = ProviderStub.ready_transcode()
    info = response |> get_in(["transcode", "transcodedInfo"]) |> Map.merge(changes)
    put_in(response, ["transcode", "transcodedInfo"], info)
  end

  # One chapter whose track count times the byte size totals the given
  # per-track size: several occurrences below the per-track ceiling
  # together cross the aggregate ceiling.
  defp multi_track_chapter(track_bytes, count) do
    tracks =
      for n <- 1..count do
        first_chapter_track()
        |> Map.put("fileSize", track_bytes)
        |> Map.put("trackUrl", "yoto:#existing-#{n}")
      end

    %{"key" => "01", "title" => "Many", "tracks" => tracks, "overlayLabel" => "1"}
  end

  defp assert_zero_write do
    refute_received {:provider_request, %{kind: :update}}
  end

  # The settlement of a capacity refusal: normal return, a refused row with
  # no write evidence, exactly the pre-write requests and nothing after —
  # no update, no verification read, no lingering appending or unconfirmed.
  defp assert_target_full_settlement(append) do
    persisted = Yoto.get_append!(append.id)
    assert persisted.status == :refused
    assert persisted.failure_code == :target_full
    assert persisted.claim_chapter_key == nil
    assert persisted.claim_track_reference == nil
    assert persisted.claim_digest == nil

    kinds = ProviderStub.provider_request_kinds(5)
    assert kinds == [:upload_url, :put, :poll, :list_mine, :get_card]
    refute_received {:provider_request, _request}
  end

  # The card after the first append completed: the original chapter plus
  # the first addition as chapter "02".
  defp after_first_card do
    card = valid_card()
    chapters = card["content"]["chapters"] ++ [appended_chapter()]
    put_in(card, ["content", "chapters"], chapters)
  end

  # The card after both appends completed: chapters "01", "02" and "03".
  defp after_second_card do
    card = after_first_card()

    third =
      appended_chapter()
      |> Map.put("key", "03")
      |> Map.put("title", "The second book")

    chapters = card["content"]["chapters"] ++ [third]
    put_in(card, ["content", "chapters"], chapters)
  end

  # Damages the first chapter title in the updated card so the digest
  # mismatches: the addition is present but preservation is broken.
  defp damage_first_chapter(card) do
    chapters =
      List.update_at(card["content"]["chapters"], 0, &Map.put(&1, "title", "DAMAGED"))

    put_in(card, ["content", "chapters"], chapters)
  end

  defp other_valid_card do
    valid_card() |> Map.put("cardId", @other_playlist_id)
  end

  defp other_updated_card do
    updated_card() |> Map.put("cardId", @other_playlist_id)
  end

  defp playlist_card(playlist_id), do: Map.put(valid_card(), "cardId", playlist_id)

  defp stub_target_valid(card_or_playlist_id \\ @playlist_id)

  defp stub_target_valid(card) when is_map(card) do
    stub_target_read(Map.get(card, "cardId", @playlist_id), card)
  end

  defp stub_target_valid(playlist_id) when is_binary(playlist_id) do
    stub_target_read(playlist_id, playlist_card(playlist_id))
  end

  defp stub_target_read(playlist_id, card) do
    Req.Test.stub(
      self(),
      ProviderStub.plug(self(), [
        ProviderStub.list_mine_response([{playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(card)
      ])
    )
  end

  defp stub_other_target_valid do
    Req.Test.stub(
      self(),
      ProviderStub.plug(self(), [
        ProviderStub.list_mine_response([{@other_playlist_id, @playlist_title}]),
        ProviderStub.get_card_response(other_valid_card())
      ])
    )
  end

  defp stub_provider(responses) do
    Req.Test.stub(self(), ProviderStub.plug(self(), responses))
  end

  defp drain_yoto, do: Oban.drain_queue(queue: :yoto)
end
