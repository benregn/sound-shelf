defmodule SoundShelf.Yoto.DeliveryWorkerTest do
  @moduledoc """
  Queue-drained delivery-worker coverage against a controlled HTTP provider.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Repo
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Client
  alias SoundShelf.Yoto.DeliveryFixture
  alias SoundShelf.Yoto.DeliveryOrchestrator
  alias SoundShelf.Yoto.DeliveryWorker
  alias SoundShelf.Yoto.FinchRewriteAdapter
  alias SoundShelf.Yoto.MediaUpload
  alias SoundShelf.Yoto.TokenClient
  alias SoundShelf.Yoto.TransportServer

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @worker "SoundShelf.Yoto.DeliveryWorker"
  @upload_id "-JTCEUt18dYMVDUx_8Ncy"
  @signed_url "https://signed-upload.example.test/upload/#{@upload_id}?X-Amz-Signature=signed-query-canary&x-id=PutObject"
  @transcoded_hash "ZCLKqoOhYCsXwwANZyIoaKSPHO8np9ohLD36dtGfjQE"
  @card_id "31yYU"
  @cover_media_url "https://card-content.aws.fooropa.com/1bErAD2CBDPwN88jdjBO7aVSR1OGL5DOq05fyz6PioCs~/pub/uiM3MMWgQkG_zdd_EYHd93Z2OQSH5Hn069wDGdWANMc"
  @active_states [:available, :scheduled, :executing, :retryable, :suspended]

  setup %{tmp_dir: root} do
    Req.Test.verify_on_exit!()
    Process.put({Client, :req_test_options}, plug: {Req.Test, self()})
    Process.put({TokenClient, :req_test_options}, plug: {Req.Test, self()})

    {:ok, root: root}
  end

  describe "successful delivery" do
    test "drains the real job through upload, polling and one playlist create", %{root: root} do
      {%{ready: ready} = fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(ready)
      import_jobs_before = import_job_count(ready.id)
      stub_provider(put_success_responses())

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert persisted.playlist_title == ready.title
      assert persisted.failure_code == nil

      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == ready.id

      requests = receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]

      [upload, put, poll, create] = requests
      assert_upload_request(upload, fixture)
      assert_put_request(put, fixture)
      assert poll.query == %{"loudnorm" => "false"}
      assert_create_payload(create, ready.title)
      assert import_job_count(ready.id) == import_jobs_before
    end

    test "a marked delivery uploads each ordered part and creates one chaptered playlist", %{
      root: root
    } do
      fixture = ready_fixture(root)

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      DeliveryFixture.connect()

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      assert delivery.marked_positions_ms == [100]

      # Replace the master path with longer but valid audio after the first
      # extraction began. The stable view pins the accepted inode, so the
      # second part must still come from the original short master.
      replacement_root = Path.join(root, "replacement-source")
      File.mkdir_p!(replacement_root)
      replacement_bytes = replacement_root |> MediaFixtures.looped_mp3(2) |> File.read!()
      master_file = Path.join(fixture.storage_root, fixture.master_path)

      replace_during_first_upload = fn conn ->
        replacement = master_file <> ".replacement-temp"
        File.write!(replacement, replacement_bytes)
        File.chmod!(replacement, 0o600)
        File.rename!(replacement, master_file)

        send_json(conn, 200, %{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })
      end

      stub_provider([
        {:upload_url, replace_during_first_upload},
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered

      requests = receive_provider_requests(7)

      assert Enum.map(requests, & &1.kind) == [
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :put,
               :poll,
               :create
             ]

      put_bodies = requests |> Enum.filter(&(&1.kind == :put)) |> Enum.map(& &1.body)
      assert [_first_part, _second_part] = put_bodies
      assert Enum.all?(put_bodies, &(byte_size(&1) < div(byte_size(replacement_bytes), 2)))

      uploads = Enum.filter(requests, &(&1.kind == :upload_url))
      puts = Enum.filter(requests, &(&1.kind == :put))
      upload_put_pairs = Enum.zip(uploads, puts)
      assert [_first_pair, _second_pair] = upload_put_pairs
      refute Enum.empty?(upload_put_pairs)

      Enum.each(upload_put_pairs, fn {upload, put} ->
        put_sha_256 = put.body |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)
        assert upload.query["sha256"] == put_sha_256
      end)

      create = List.last(requests)
      chapters = create.json["content"]["chapters"]
      assert Enum.map(chapters, & &1["title"]) == ["Introduction", "Chapter 1"]
      assert Enum.map(chapters, & &1["key"]) == ["01", "02"]

      assert Enum.all?(chapters, fn chapter ->
               [track] = chapter["tracks"]

               track["title"] == chapter["title"] and
                 String.starts_with?(track["trackUrl"], "yoto:#")
             end)

      refute_part_temporaries(fixture.storage_root, fixture.ready.storage_directory)
    end

    test "a marked checksum reuse skips that part's PUT and still creates once", %{root: root} do
      fixture = ready_fixture(root)
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        reuse_upload_url_response(),
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered

      assert provider_request_kinds(6) == [
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :poll,
               :create
             ]
    end

    test "a marked delivery refreshes expired credentials during polling and before the playlist create",
         %{root: root} do
      fixture = ready_fixture(root)
      DeliveryFixture.connect_expired()

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      expire_during_pending_poll = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        send_json(conn, 200, %{})
      end

      expire_during_final_poll = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        send_json(conn, 200, ready_transcode())
      end

      stub_provider([
        {:token, {:json, 200, refreshed_token_response("rotated-access-one")}},
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, expire_during_pending_poll},
        {:token, {:json, 200, refreshed_token_response("rotated-access-two")}},
        {:poll, {:json, 200, ready_transcode()}},
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, expire_during_final_poll},
        {:token, {:json, 200, refreshed_token_response("rotated-access-three")}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered

      requests = receive_provider_requests(11)

      assert Enum.map(requests, & &1.kind) == [
               :token,
               :upload_url,
               :put,
               :poll,
               :token,
               :poll,
               :upload_url,
               :put,
               :poll,
               :token,
               :create
             ]

      assert Enum.at(requests, 1).authorization == "Bearer rotated-access-one"
      assert Enum.at(requests, 3).authorization == "Bearer rotated-access-one"
      assert Enum.at(requests, 5).authorization == "Bearer rotated-access-two"
      assert Enum.at(requests, 6).authorization == "Bearer rotated-access-two"
      assert Enum.at(requests, 8).authorization == "Bearer rotated-access-two"
      assert List.last(requests).authorization == "Bearer rotated-access-three"

      put_requests = Enum.filter(requests, &(&1.kind == :put))
      assert Enum.all?(put_requests, &is_nil(&1.authorization))
    end

    test "a failed final marked refresh writes no playlist and fails safely", %{root: root} do
      fixture = ready_fixture(root)
      DeliveryFixture.connect_expired()

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      expire_during_final_poll = fn conn ->
        Repo.query!("UPDATE yoto_connection SET expires_at = '2020-01-01 00:00:00+00'")
        send_json(conn, 200, ready_transcode())
      end

      stub_provider([
        {:token, {:json, 200, refreshed_token_response("rotated-access-token")}},
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, expire_during_final_poll},
        {:token, {:json, 400, %{"error" => "invalid_grant"}}}
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :reconnect_required
      assert Yoto.current_connection!().reconnect_required

      requests = receive_provider_requests(8)

      assert Enum.map(requests, & &1.kind) == [
               :token,
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :put,
               :poll,
               :token
             ]

      refute Enum.any?(requests, &(&1.kind in [:create, :update]))
    end

    test "the orchestrator runs without Oban perform mechanics", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider(put_success_responses())

      assert :ok = DeliveryOrchestrator.run(delivery.id)

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert provider_request_kinds(4) == [:upload_url, :put, :poll, :create]
    end

    test "checksum reuse skips PUT but still validates the transcode and creates once", %{
      root: root
    } do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider(reuse_success_responses())

      assert %{success: 1, failure: 0} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered

      requests = receive_provider_requests(3)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :poll, :create]
    end

    test "reopening the same job and replaying a terminal job send no further requests", %{
      root: root
    } do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered
      receive_provider_requests(4)

      assert :ok = DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
      reinsert_delivery_job(delivery.id)
      assert %{success: 1} = drain_yoto()
      refute_received {:provider_request, _request}

      assert {:error, _duplicate} = Yoto.accept_delivery(delivery.audiobook_id)

      assert {:error, _not_failed} =
               delivery.id |> Yoto.get_delivery!() |> Yoto.retry_delivery()
    end

    test "an over-hour book delivers with its returned duration and an unchanged master", %{
      root: root
    } do
      fixture = ready_fixture(root)
      master_path = Path.join(fixture.storage_root, fixture.master_path)

      # The real over-hour master replaces the short fixture before
      # acceptance: every eligibility read probes these exact bytes.
      long_audio = MediaFixtures.looped_mp3(root, 3_660)
      File.cp!(long_audio, master_path)
      File.chmod!(master_path, 0o600)

      assert {:ok, probed} = Audio.probe(master_path)
      assert probed.duration > 3_600
      assert File.stat!(master_path).size <= 100_000_000

      # The public eligibility read takes only the ID: no probe seam, no
      # root override. The real over-hour master is eligible as it is.
      assert {:ok, :eligible} = Yoto.delivery_eligibility(fixture.ready.id)

      DeliveryFixture.connect()
      assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)

      checksum_before = :crypto.hash(:sha256, File.read!(master_path))

      long_transcode =
        put_in(ready_transcode(), ["transcode", "transcodedInfo", "duration"], 3_660.5)

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, long_transcode}},
        create_response()
      ])

      assert %{success: 1, failure: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert persisted.playlist_title == fixture.ready.title
      assert persisted.failure_code == nil

      requests = receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]

      create = List.last(requests)
      refute Map.has_key?(create.json, "cardId")
      assert [chapter] = create.json["content"]["chapters"]
      assert [track] = chapter["tracks"]
      assert track["duration"] == 3_660.5
      assert track["trackUrl"] == "yoto:#" <> @transcoded_hash
      assert create.json["metadata"]["media"]["duration"] == 3_660.5

      assert :crypto.hash(:sha256, File.read!(master_path)) == checksum_before
    end

    test "a long Unicode title is bounded without changing the library title", %{root: root} do
      long_title =
        "T́he very long audiobook title with words and combining marks " <>
          String.duplicate("áb🙂 ", 35) <> String.duplicate("x", 80)

      fixture = ready_fixture(root, long_title)
      DeliveryFixture.connect()

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id)

      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()
      persisted = Yoto.get_delivery!(delivery.id)

      assert persisted.status == :delivered
      assert String.length(persisted.playlist_title) <= 140
      assert String.trim(persisted.playlist_title) != ""
      assert Library.get_audiobook!(fixture.ready.id).title == long_title

      requests = receive_provider_requests(4)
      create = List.last(requests)
      assert create.json["title"] == persisted.playlist_title

      assert create.json["content"]["chapters"] |> hd() |> Map.get("title") ==
               persisted.playlist_title
    end
  end

  describe "cover enrichment" do
    test "saved cover bytes are uploaded once and enrich the single create", %{root: root} do
      {fixture, delivery} = accepted_delivery(root, :saved)
      subscribe_delivery(fixture.ready)
      import_jobs_before = import_job_count(fixture.ready.id)
      stub_provider(covered_success_responses())

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert persisted.playlist_title == fixture.ready.title
      assert persisted.failure_code == nil

      requests = receive_provider_requests(5)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :cover, :create]

      [upload, put, poll, cover, create] = requests
      assert_upload_request(upload, fixture)
      assert_put_request(put, fixture)
      assert poll.query == %{"loudnorm" => "false"}

      assert cover.method == "POST"
      assert cover.host == "api.yotoplay.com"
      assert cover.path == "/media/coverImage/user/me/upload"
      assert cover.query == %{"autoconvert" => "true", "coverType" => "default"}
      assert cover.authorization == "Bearer synthetic-access-token"
      assert cover.content_type == "image/jpeg"
      assert cover.body == fixture.cover_bytes

      assert_create_payload(create, fixture.ready.title)
      assert create.json["metadata"]["cover"] == %{"imageL" => @cover_media_url}

      # The original cover URL is never fetched, embedded or parametrized.
      assert fixture.ready.cover_image_url =~ "covers.example.test"
      refute Jason.encode!(create.json) =~ fixture.ready.cover_image_url
      refute_received {:provider_request, _request}
      refute_received {:unexpected_provider_request, _kind, _response}
      assert import_job_count(fixture.ready.id) == import_jobs_before

      # The library's own cover result is untouched by the delivery.
      audiobook = Library.get_audiobook!(fixture.ready.id)
      assert audiobook.cover_path == fixture.cover_path
      assert audiobook.cover_error == nil
    end

    test "a delivered covered job replays with zero further requests", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root, :saved)
      stub_provider(covered_success_responses())

      assert %{success: 1} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered
      receive_provider_requests(5)

      assert_replay_is_inert(delivery)
    end

    test "a missing cover skips the upload and delivers audio-only with a bounded warning", %{
      root: root
    } do
      {fixture, delivery} = accepted_delivery(root, :missing)
      stub_provider(put_success_responses())

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
        end)

      assert log =~ "event=yoto_delivery_cover_skipped"
      assert log =~ "id=#{delivery.id}"
      assert log =~ "reason=no_cover"

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.failure_code == nil

      requests = receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
      create = List.last(requests)
      assert_create_payload(create, fixture.ready.title)
      refute Map.has_key?(create.json["metadata"], "cover")
      refute Jason.encode!(create.json) =~ fixture.ready.cover_image_url
      refute_received {:provider_request, _request}

      assert Library.get_audiobook!(fixture.ready.id).cover_path == nil
    end

    test "an unreadable cover skips the upload and delivers audio-only", %{root: root} do
      {fixture, delivery} = accepted_delivery(root, :unreadable)
      stub_provider(put_success_responses())

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
        end)

      assert log =~ "event=yoto_delivery_cover_skipped"
      assert log =~ "reason=cover_unavailable"

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.failure_code == nil

      requests = receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
      create = List.last(requests)
      assert_create_payload(create, fixture.ready.title)
      refute Map.has_key?(create.json["metadata"], "cover")
      refute_received {:provider_request, _request}

      # The recorded cover reference itself is unchanged: the delivery neither
      # repairs nor re-records the library's cover result.
      audiobook = Library.get_audiobook!(fixture.ready.id)
      assert audiobook.cover_path == fixture.cover_path
      assert audiobook.cover_error == nil
    end

    test "a refused cover upload still delivers audio-only in the same single create", %{
      root: root
    } do
      {fixture, delivery} = accepted_delivery(root, :saved)

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        {:cover, {:json, 403, %{"error" => %{"code" => "forbidden"}}}},
        create_response()
      ])

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
        end)

      assert log =~ "event=yoto_delivery_cover_skipped"
      assert log =~ "reason=upstream_rejected"

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.playlist_id == @card_id
      assert persisted.failure_code == nil

      requests = receive_provider_requests(5)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :cover, :create]
      create = List.last(requests)
      assert_create_payload(create, fixture.ready.title)
      assert create.json["metadata"]["media"] == %{"duration" => 59.5, "fileSize" => 1_536_000}
      refute Map.has_key?(create.json["metadata"], "cover")
      refute_received {:provider_request, _request}

      audiobook = Library.get_audiobook!(fixture.ready.id)
      assert audiobook.cover_path == fixture.cover_path
      assert audiobook.cover_error == nil
    end

    test "an unexpected cover read shape degrades to audio-only instead of raising", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root, :saved)
      stub_provider(put_success_responses())

      # No natural state produces this shape — the trusted read always sets
      # bytes and media type for an available cover — so the test stubs the
      # read seam with the latent shape the typed struct does not prevent.
      Process.put({DeliveryOrchestrator, :cover_read}, fn _audiobook_id ->
        {:ok, %{outcome: :available, bytes: nil, media_type: nil}}
      end)

      log =
        capture_log(fn ->
          assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
        end)

      assert log =~ "event=yoto_delivery_cover_skipped"
      assert log =~ "reason=cover_unavailable"

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered
      assert persisted.failure_code == nil

      requests = receive_provider_requests(4)
      assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
      refute Map.has_key?(List.last(requests).json["metadata"], "cover")
      refute_received {:provider_request, _request}
    end
  end

  describe "transition actions" do
    test "terminal transitions require their persisted source state and validate the association",
         %{
           root: root
         } do
      {_fixture, delivery} = accepted_delivery(root)

      assert {:error, _not_creating} = Yoto.complete_delivery(delivery, @card_id, "Title")
      assert {:error, _not_creating} = Yoto.mark_delivery_unknown(delivery)
      assert {:error, _invalid} = Yoto.fail_pending_delivery(delivery, :create_rejected)

      assert {:ok, failed} = Yoto.fail_pending_delivery(delivery, :upload_failed)
      assert failed.status == :failed
      assert failed.failure_code == :upload_failed

      assert {:error, _stale_pending} = Yoto.complete_delivery(delivery, @card_id, "Title")
      assert {:error, _not_pending} = Yoto.fail_pending_delivery(failed, :upload_failed)
    end

    test "completion writes the validated card and exact title in one delivered update", %{
      root: root
    } do
      {_fixture, delivery} = accepted_delivery(root)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)

      for {playlist_id, title} <- [
            {"BAD-!", "Title"},
            {"TOOLONG", "Title"},
            {@card_id, ""},
            {@card_id, "   "},
            {@card_id, String.duplicate("x", 141)}
          ] do
        assert {:error, _invalid} = Yoto.complete_delivery(claimed, playlist_id, title)
      end

      title = "Exact submitted title"
      assert {:ok, delivered} = Yoto.complete_delivery(claimed, @card_id, title)
      assert delivered.status == :delivered
      assert delivered.playlist_id == @card_id
      assert delivered.playlist_title == title

      assert {:error, _lost_transition} = Yoto.complete_delivery(claimed, "aaaaA", "Other")
      assert {:error, _lost_transition} = Yoto.mark_delivery_unknown(claimed)
      assert Yoto.get_delivery!(delivery.id).status == :delivered
    end

    test "unknown is guarded and delivered rows cannot be overwritten", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
      assert {:ok, unknown} = Yoto.mark_delivery_unknown(claimed)
      assert unknown.status == :unknown

      assert {:error, _lost_transition} = Yoto.complete_delivery(claimed, @card_id, "Title")
      assert Yoto.get_delivery!(delivery.id).status == :unknown
    end
  end

  describe "pre-create failures" do
    test "an exhausted shared marked budget uploads nothing and creates no playlist", %{
      root: root
    } do
      fixture = ready_fixture(root)
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      Process.put({MediaUpload, :marked_budget_ms}, 0)
      stub_provider([])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :chapter_audio_failed
      refute_received {:provider_request, _request}

      refute_part_temporaries(fixture.storage_root, fixture.ready.storage_directory)
    end

    test "a master removed after acceptance fails before any remote call", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      File.rm!(master_file)
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :master_unavailable
      assert persisted.playlist_id == nil
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
      refute_received {:provider_request, _request}
    end

    test "a master replaced between checksum and upload still uploads the checksummed version",
         %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      original_bytes = File.read!(master_file)

      original_sha_256 =
        original_bytes |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      # The chapter write replaces the master path atomically. Simulating it
      # here means writing the replacement aside and renaming it over the
      # master path, exactly like the safe replace does.
      upload_response = fn conn ->
        replacement = master_file <> ".replacement-temp"
        File.write!(replacement, "chaptered replacement bytes")
        File.rename!(replacement, master_file)

        send_json(conn, 200, %{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })
      end

      stub_provider([
        {:upload_url, upload_response},
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered

      [upload, put, poll, create] = receive_provider_requests(4)
      assert upload.query["sha256"] == original_sha_256
      assert put.body == original_bytes
      assert put.content_length == original_bytes |> byte_size() |> Integer.to_string()
      assert poll.query == %{"loudnorm" => "false"}
      assert_create_payload(create, fixture.ready.title)

      # The master path carries the replacement, but the checksum and the
      # uploaded bytes both describe the replaced version.
      assert File.read!(master_file) == "chaptered replacement bytes"
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id

      # The stable view is released after the upload.
      book_directory = Path.dirname(master_file)
      entries = File.ls!(book_directory)
      refute Enum.any?(entries, &String.starts_with?(&1, ".stable-view-"))
    end

    test "a restore overlapping checksum and upload still uploads the checksummed version",
         %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      original_bytes = File.read!(master_file)

      write_and_finish_chapters(fixture)
      chaptered_bytes = File.read!(master_file)
      refute chaptered_bytes == original_bytes

      chaptered_sha_256 =
        chaptered_bytes |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      upload_response = fn conn ->
        # The restore replaces the master path atomically between the checksum
        # and the upload. The stable view still proves both reads belong to
        # the chaptered version the delivery started from.
        assert :ok =
                 ChapterWriteWorker.perform(
                   %Oban.Job{
                     args: %{"audiobook_id" => fixture.ready.id, "operation" => "restore"}
                   },
                   root: fixture.storage_root
                 )

        send_json(conn, 200, %{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })
      end

      stub_provider([
        {:upload_url, upload_response},
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered

      [upload, put | _requests] = receive_provider_requests(4)
      assert upload.query["sha256"] == chaptered_sha_256
      assert put.body == chaptered_bytes
      assert put.content_length == chaptered_bytes |> byte_size() |> Integer.to_string()

      # The library file really was restored underneath the send; neither its
      # checksum nor its uploaded bytes mixed the two versions.
      assert File.read!(master_file) == original_bytes
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
    end

    test "a master removed between checksum and upload still uploads the checksummed version",
         %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      original_bytes = File.read!(master_file)

      upload_response = fn conn ->
        File.rm!(master_file)

        send_json(conn, 200, %{
          "upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}
        })
      end

      stub_provider([
        {:upload_url, upload_response},
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :delivered

      [upload, put | _requests] = receive_provider_requests(4)
      assert put.body == original_bytes

      assert upload.query["sha256"] ==
               original_bytes |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

      refute File.exists?(master_file)
    end

    test "a stream failure on the real Finch transport persists failed", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      master_file = Path.join(fixture.storage_root, fixture.master_path)
      # The stable view shares the master's inode, so removing the master
      # path can no longer break the stream. Revoking the inode's
      # permissions does, and keeps exercising the lazy stream failure.
      server = TransportServer.start(self(), fn -> File.chmod!(master_file, 0) end)
      api_path = "/media/transcode/audio/uploadUrl"
      transport_key = FinchRewriteAdapter.install(server.port, server.cacertfile)

      on_exit(fn ->
        FinchRewriteAdapter.remove(transport_key)
        TransportServer.stop(server)
      end)

      Process.put({Client, :req_test_options},
        adapter: FinchRewriteAdapter,
        finch_private: %{yoto_transport_target: transport_key}
      )

      capture_log(fn ->
        assert %{success: 1, failure: 0, discard: 0} = drain_yoto()
      end)

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed
      assert persisted.playlist_id == nil
      assert_received {:yoto_transport_request, "GET", ^api_path, query, "", headers}
      assert URI.decode_query(query)["sha256"]
      assert {"authorization", "Bearer synthetic-access-token"} in headers
      refute_received {:yoto_transport_request, _method, _path, _query, _body, _headers}
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
    end

    test "a master that grows beyond the byte ceiling fails as too large", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      make_sparse_oversize(Path.join(fixture.storage_root, fixture.master_path))
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :too_large
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
      refute_received {:provider_request, _request}
    end

    test "an unusable credential vault fails as connection-unavailable before media calls", %{
      root: root
    } do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)
      stop_vault()
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :connection_unavailable
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
      refute_received {:provider_request, _request}
    end

    test "an upload-url rejection fails before the PUT, polling or creating", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider([{:upload_url, {:json, 500, %{"error" => "unavailable"}}}])

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed
      assert provider_request_kinds(1) == [:upload_url]
      refute_received {:provider_request, _request}
    end

    test "a marked connection fails as reconnect-required before media calls", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      connection = Yoto.current_connection!()
      assert {:ok, _marked} = Yoto.require_reconnection(connection)
      subscribe_delivery(fixture.ready)
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :reconnect_required
      refute_received {:provider_request, _request}
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
    end

    test "an expired refresh is sent once and a refusal fails as reconnect-required", %{
      root: root
    } do
      fixture = ready_fixture(root)
      DeliveryFixture.connect_expired()

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id)

      stub_provider([{:token, {:json, 400, %{"error" => "invalid_grant"}}}])

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :reconnect_required
      assert Yoto.current_connection!().reconnect_required

      assert [%{kind: :token}] = receive_provider_requests(1)
      refute_received {:provider_request, _request}
    end

    test "PUT rejection fails the delivery before polling or creating", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 403}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed
      assert provider_request_kinds(2) == [:upload_url, :put]
      refute_received {:provider_request, _request}
    end

    test "a provider failure on a later marked part creates no playlist and removes its temporary",
         %{root: root} do
      fixture = ready_fixture(root)
      DeliveryFixture.connect()

      assert {:ok, _mark} =
               Library.mark_chapter(fixture.ready.id, %{position_ms: 100},
                 private_arguments: %{storage_root: fixture.storage_root}
               )

      assert {:ok, delivery} =
               Yoto.accept_delivery(fixture.ready.id, %{segmentation: :marked_chapters})

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        upload_url_response(),
        {:put, {:empty, 500}},
        create_response()
      ])

      assert %{success: 1, failure: 0, discard: 0} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed

      assert provider_request_kinds(5) == [
               :upload_url,
               :put,
               :poll,
               :upload_url,
               :put
             ]

      refute_part_temporaries(fixture.storage_root, fixture.ready.storage_directory)
    end

    test "a well-formed partial transcode keeps polling before one create", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)

      partial = %{
        "transcode" => %{"transcodedSha256" => @transcoded_hash, "transcodedInfo" => %{}}
      }

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, partial}},
        {:poll, {:json, 200, ready_transcode()}},
        create_response()
      ])

      assert %{success: 1} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :delivered
      assert provider_request_kinds(5) == [:upload_url, :put, :poll, :poll, :create]
    end

    test "unrecognized in-progress transcode shapes keep polling before one create", %{root: root} do
      for shape <- [%{}, %{"transcode" => %{}}, %{"transcode" => %{"unrelated" => true}}] do
        {_fixture, delivery} = accepted_delivery(root)

        stub_provider([
          upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, shape}},
          {:poll, {:json, 200, ready_transcode()}},
          create_response()
        ])

        assert %{success: 1} = drain_yoto()
        assert Yoto.get_delivery!(delivery.id).status == :delivered
        assert provider_request_kinds(5) == [:upload_url, :put, :poll, :poll, :create]
      end
    end

    test "malformed, rejected and over-limit transcodes fail before create", %{root: root} do
      failure_bodies = [
        %{"transcode" => %{"transcodedSha256" => 42}},
        %{"error" => %{"code" => "rejected"}},
        put_in(ready_transcode(), ["transcode", "transcodedInfo", "fileSize"], 100_000_001),
        put_in(ready_transcode(), ["transcode", "transcodedInfo", "duration"], 0)
      ]

      for body <- failure_bodies do
        {_fixture, delivery} = accepted_delivery(root)

        stub_provider([
          upload_url_response(),
          {:put, {:empty, 200}},
          {:poll, {:json, 200, body}},
          create_response()
        ])

        assert %{success: 1} = drain_yoto()
        persisted = Yoto.get_delivery!(delivery.id)
        assert persisted.status == :failed
        assert persisted.failure_code == :transcode_failed
        assert provider_request_kinds(3) == [:upload_url, :put, :poll]
        refute_received {:provider_request, _request}
      end
    end

    test "a step failure logs its bounded reason without tokens, URLs or response bodies", %{
      root: root
    } do
      {_fixture, delivery} = accepted_delivery(root)

      rejected = %{
        "error" => %{"code" => "rejected", "detail" => "poll-response-body-canary-x9z"}
      }

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, rejected}},
        create_response()
      ])

      log =
        capture_log(fn ->
          assert %{success: 1} = drain_yoto()
        end)

      assert Yoto.get_delivery!(delivery.id).failure_code == :transcode_failed
      assert log =~ "event=yoto_media_upload_failed"
      assert log =~ "code=transcode_failed"
      assert log =~ "reason=transcode_rejected"

      for canary <- [
            "synthetic-access-token",
            "synthetic-refresh-token",
            "signed-query-canary",
            "poll-response-body-canary-x9z"
          ] do
        refute log =~ canary
      end

      {_fixture, malformed_delivery} = accepted_delivery(root)

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, %{"transcode" => %{"transcodedSha256" => 42}}}},
        create_response()
      ])

      log =
        capture_log(fn ->
          assert %{success: 1} = drain_yoto()
        end)

      assert Yoto.get_delivery!(malformed_delivery.id).failure_code == :transcode_failed
      assert log =~ "reason=invalid_response"
      refute log =~ "signed-query-canary"
    end

    test "checksum reuse applies the same transcode validation", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      body = put_in(ready_transcode(), ["transcode", "transcodedInfo", "duration"], 0)

      stub_provider([
        reuse_upload_url_response(),
        {:poll, {:json, 200, body}},
        create_response()
      ])

      assert %{success: 1} = drain_yoto()
      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :transcode_failed
      assert provider_request_kinds(2) == [:upload_url, :poll]
    end

    test "transcode deadline exhaustion is a terminal timeout before create", %{root: root} do
      install_fake_clock()
      {_fixture, delivery} = accepted_delivery(root)

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll,
         fn conn ->
           advance_fake_clock(1_800_001)
           send_json(conn, 200, ready_transcode())
         end},
        create_response()
      ])

      assert %{success: 1} = drain_yoto()
      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :transcode_timeout
      assert provider_request_kinds(3) == [:upload_url, :put, :poll]
      refute_received {:provider_request, _request}
    end
  end

  describe "post-claim ambiguity" do
    test "a create timeout records unknown and blocks clicks, retry and replay", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)

      stub_provider(create_error_responses({:transport, :timeout}))

      assert %{success: 1} = drain_yoto()
      assert_unknown_delivery(delivery.id)
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
      assert_create_was_attempted_once()
      assert_replay_is_inert(delivery)
    end

    test "a lost create reply records unknown and blocks another create", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider(create_error_responses({:transport, :closed}))

      assert %{success: 1} = drain_yoto()
      assert_unknown_delivery(delivery.id)
      assert_create_was_attempted_once()
      assert_replay_is_inert(delivery)
    end

    test "a malformed successful create response records unknown", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      stub_provider(create_error_responses({:json, 200, %{}}))

      assert %{success: 1} = drain_yoto()
      assert_unknown_delivery(delivery.id)
      assert_create_was_attempted_once()
      assert_replay_is_inert(delivery)
    end

    test "a crash after the claim leaves creating without a fake outgoing create", %{root: root} do
      {fixture, delivery} = accepted_delivery(root)
      subscribe_delivery(fixture.ready)

      crash =
        {:before_dispatch,
         fn _conn ->
           send(self(), {:status_at_create_entry, Yoto.get_delivery!(delivery.id).status})
           raise "simulated create entry crash"
         end}

      stub_provider([
        upload_url_response(),
        {:put, {:empty, 200}},
        {:poll, {:json, 200, ready_transcode()}},
        {:create, crash}
      ])

      assert %{discard: 1} = drain_yoto()

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :creating
      assert persisted.playlist_id == nil
      assert_received {:status_at_create_entry, :creating}

      # The worker itself crashed before it could announce a result, but the
      # job-settlement listener still publishes the same ID-only invalidation.
      assert_received {:yoto_delivery_changed, audiobook_id}
      assert audiobook_id == fixture.ready.id
      assert provider_request_kinds(3) == [:upload_url, :put, :poll]
      refute_received {:provider_request, _request}
      assert_replay_is_inert(delivery)
    end

    test "a failed local association update records unknown after a valid create", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)

      Repo.query!(
        "ALTER TABLE yoto_deliveries ADD CONSTRAINT reject_delivered_for_test CHECK (status <> 'delivered')",
        []
      )

      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()
      assert_unknown_delivery(delivery.id)
      assert_create_was_attempted_once()
      assert_replay_is_inert(delivery)
    end
  end

  describe "job shape and duplicate claims" do
    test "the committed job is serial, ID-only and single-attempt", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)

      query =
        from(job in Oban.Job,
          where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery.id
        )

      assert [job] = Repo.all(query)
      assert job.args == %{"delivery_id" => delivery.id}
      assert job.queue == "yoto"
      assert job.max_attempts == 1
    end

    test "missing and malformed job arguments perform no remote work" do
      missing_id = Ash.UUIDv7.generate()

      assert :ok = DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => missing_id}})

      assert {:error, :invalid_arguments} =
               DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => "not-a-uuid"}})

      assert {:error, :invalid_arguments} =
               DeliveryWorker.perform(%Oban.Job{
                 args: %{"delivery_id" => missing_id, "extra" => true}
               })

      assert {:error, :invalid_arguments} = DeliveryWorker.perform(%Oban.Job{args: %{}})
      refute_received {:provider_request, _request}
    end

    test "non-pending replay and a competing prior claim perform no remote work", %{root: root} do
      {_fixture, delivery} = accepted_delivery(root)
      assert {:ok, _claimed} = Yoto.claim_delivery_creation(delivery)
      stub_provider(put_success_responses())

      assert %{success: 1} = drain_yoto()
      assert Yoto.get_delivery!(delivery.id).status == :creating
      refute_received {:provider_request, _request}
    end
  end

  # Writes one chapter into the fixture's real master through the chapter
  # job, then writes the job completion manual performs do not write. The
  # restore overlap itself is exercised by the test that uses the fixture.
  defp write_and_finish_chapters(fixture) do
    audiobook = fixture.ready
    storage_root = fixture.storage_root

    assert {:ok, _mark} =
             Library.mark_chapter(audiobook.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, %{outcome: :started}} =
             Library.save_chapters(audiobook.id,
               private_arguments: %{storage_root: storage_root}
             )

    assert :ok =
             ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => audiobook.id}},
               root: storage_root
             )

    query =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^audiobook.id
      )

    Repo.delete_all(query)
  end

  defp accepted_delivery(root, cover \\ nil) do
    fixture = ready_fixture(root, nil, cover)
    DeliveryFixture.connect()

    assert {:ok, delivery} = Yoto.accept_delivery(fixture.ready.id)

    {fixture, delivery}
  end

  defp ready_fixture(root, title \\ nil, cover \\ nil) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "input-#{System.unique_integer([:positive])}")

    fixture =
      DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root, title, cover: cover)

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    fixture
  end

  defp subscribe_delivery(ready) do
    Phoenix.PubSub.subscribe(SoundShelf.PubSub, Yoto.delivery_topic!(ready.id))
  end

  defp stop_vault do
    :ok = Supervisor.terminate_child(SoundShelf.Supervisor, SoundShelf.Yoto.Vault)

    ExUnit.Callbacks.on_exit(fn ->
      case Supervisor.restart_child(SoundShelf.Supervisor, SoundShelf.Yoto.Vault) do
        {:ok, _pid} -> :ok
        {:error, :running} -> :ok
      end
    end)
  end

  defp drain_yoto, do: Oban.drain_queue(queue: :yoto)

  defp put_success_responses do
    [
      upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ready_transcode()}},
      create_response()
    ]
  end

  defp reuse_success_responses do
    [
      reuse_upload_url_response(),
      {:poll, {:json, 200, ready_transcode()}},
      create_response()
    ]
  end

  defp create_error_responses(create_response) do
    [
      upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ready_transcode()}},
      {:create, create_response}
    ]
  end

  defp upload_url_response do
    {:upload_url, {:json, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => @signed_url}}}}
  end

  defp reuse_upload_url_response do
    {:upload_url, {:json, 200, %{"upload" => %{"uploadId" => @upload_id, "uploadUrl" => nil}}}}
  end

  defp create_response do
    {:create, {:json, 200, %{"card" => %{"cardId" => @card_id}}}}
  end

  defp cover_response do
    {:cover,
     {:json, 200,
      %{
        "coverImage" => %{
          "mediaId" => "uiM3MMWgQkG_zdd_EYHd93Z2OQSH5Hn069wDGdWANMc",
          "mediaUrl" => @cover_media_url
        }
      }}}
  end

  defp covered_success_responses do
    [
      upload_url_response(),
      {:put, {:empty, 200}},
      {:poll, {:json, 200, ready_transcode()}},
      cover_response(),
      create_response()
    ]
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

  defp ready_transcode do
    %{
      "transcode" => %{
        "transcodedSha256" => @transcoded_hash,
        "transcodedInfo" => %{
          "duration" => 59.5,
          "fileSize" => 1_536_000,
          "channels" => 2,
          "format" => "aac"
        }
      }
    }
  end

  defp assert_unknown_delivery(delivery_id) do
    persisted = Yoto.get_delivery!(delivery_id)
    assert persisted.status == :unknown
    assert persisted.playlist_id == nil
    assert persisted.playlist_title == nil
  end

  defp assert_create_was_attempted_once do
    requests = receive_provider_requests(4)
    assert Enum.map(requests, & &1.kind) == [:upload_url, :put, :poll, :create]
  end

  defp assert_replay_is_inert(delivery) do
    assert :ok = DeliveryWorker.perform(%Oban.Job{args: %{"delivery_id" => delivery.id}})
    assert {:error, _duplicate} = Yoto.accept_delivery(delivery.audiobook_id)

    assert {:error, _not_failed} =
             delivery.id |> Yoto.get_delivery!() |> Yoto.retry_delivery()

    reinsert_delivery_job(delivery.id)
    assert %{success: 1} = drain_yoto()
    refute_received {:provider_request, _request}
  end

  defp reinsert_delivery_job(delivery_id) do
    job =
      Oban.Job.new(%{"delivery_id" => delivery_id},
        worker: @worker,
        queue: :yoto,
        max_attempts: 1,
        unique: [period: :infinity, states: @active_states, keys: [:delivery_id]]
      )

    assert {:ok, _job} = Oban.insert(job)
  end

  defp master_download(fixture) do
    Library.master_download(fixture.ready.id)
  end

  defp assert_upload_request(request, fixture) do
    assert request.method == "GET"
    assert request.host == "api.yotoplay.com"
    assert request.path == "/media/transcode/audio/uploadUrl"

    assert {:ok, %{outcome: :available, filename: filename, path: path}} =
             master_download(fixture)

    expected_sha =
      path |> File.read!() |> then(&:crypto.hash(:sha256, &1)) |> Base.encode16(case: :lower)

    assert request.query["sha256"] == expected_sha
    assert request.query["filename"] == filename
  end

  defp assert_put_request(request, fixture) do
    assert {:ok, %{outcome: :available, path: path, media_type: media_type}} =
             master_download(fixture)

    assert request.method == "PUT"
    assert request.host == "signed-upload.example.test"
    assert request.content_type == media_type
    assert request.content_length == Integer.to_string(File.stat!(path).size)
    assert request.authorization == nil
    assert request.body == File.read!(path)
  end

  defp assert_create_payload(request, title) do
    payload = request.json
    assert request.method == "POST"
    assert request.host == "api.yotoplay.com"
    assert request.path == "/content"
    assert request.authorization == "Bearer synthetic-access-token"
    refute Map.has_key?(payload, "cardId")
    assert payload["title"] == title
    assert payload["metadata"]["media"] == %{"duration" => 59.5, "fileSize" => 1_536_000}

    assert %{
             "content" => %{
               "chapters" => [
                 %{
                   "key" => "01",
                   "title" => ^title,
                   "display" => %{"icon16x16" => nil},
                   "defaultTrackDisplay" => nil,
                   "defaultTrackAmbient" => nil,
                   "tracks" => [track]
                 }
               ]
             }
           } = payload

    assert track["key"] == "01"
    assert track["title"] == title
    assert track["type"] == "audio"
    assert track["trackUrl"] == "yoto:#" <> @transcoded_hash
    assert track["duration"] == 59.5
    assert track["fileSize"] == 1_536_000
    assert track["channels"] == "stereo"
    assert track["format"] == "aac"
    assert track["overlayLabel"] == "1"
    assert track["uid"] == ""
    assert Map.has_key?(track, "display")
    assert track["display"] == nil
  end

  defp make_sparse_oversize(path) do
    {:ok, file} = File.open(path, [:read, :write, :raw, :binary])
    :ok = :file.pwrite(file, 100_000_000, <<0>>)
    :ok = File.close(file)
  end

  defp import_job_count(audiobook_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == "SoundShelf.Library.ImportWorker" and
            job.args["audiobook_id"] == ^audiobook_id
      )

    Repo.aggregate(query, :count)
  end

  defp provider_request_kinds(count) do
    count
    |> receive_provider_requests()
    |> Enum.map(& &1.kind)
  end

  defp receive_provider_requests(count) do
    for _request_index <- 1..count do
      assert_received {:provider_request, request}
      request
    end
  end

  defp stub_provider(responses) do
    test = self()
    {:ok, agent} = Agent.start_link(fn -> responses end)

    Req.Test.stub(self(), fn conn ->
      kind = request_kind(conn)
      response = Agent.get_and_update(agent, fn [next | rest] -> {next, rest} end)
      respond_expected(conn, kind, response, test)
    end)
  end

  defp respond_expected(conn, kind, {kind, responder}, test) do
    case responder do
      {:before_dispatch, fun} ->
        fun.(conn)

      _ordinary_response ->
        {body, conn} = read_all(conn)
        send(test, {:provider_request, observe_request(conn, kind, body)})
        respond(conn, responder)
    end
  end

  defp respond_expected(conn, kind, response, test) do
    send(test, {:unexpected_provider_request, kind, response})
    Plug.Conn.send_resp(conn, :internal_server_error, "unexpected request")
  end

  defp respond(conn, {:json, status, body}), do: send_json(conn, status, body)
  defp respond(conn, {:empty, status}), do: Plug.Conn.send_resp(conn, status, "")
  defp respond(conn, {:transport, reason}), do: Req.Test.transport_error(conn, reason)
  defp respond(conn, fun) when is_function(fun, 1), do: fun.(conn)

  defp request_kind(%{method: "POST", host: "login.yotoplay.com"}), do: :token

  defp request_kind(%{method: "GET", request_path: "/media/transcode/audio/uploadUrl"}),
    do: :upload_url

  defp request_kind(%{method: "PUT"}), do: :put

  defp request_kind(%{method: "GET", request_path: "/media/upload/" <> upload_path}) do
    if upload_path == @upload_id <> "/transcoded", do: :poll, else: :unexpected
  end

  defp request_kind(%{method: "POST", request_path: "/content"}), do: :create

  defp request_kind(%{method: "POST", request_path: "/media/coverImage/user/me/upload"}),
    do: :cover

  defp request_kind(_conn), do: :unexpected

  defp observe_request(conn, kind, body) do
    conn = Plug.Conn.fetch_query_params(conn)

    %{
      kind: kind,
      method: conn.method,
      host: conn.host,
      path: conn.request_path,
      query: conn.query_params,
      authorization: req_header(conn, "authorization"),
      content_type: req_header(conn, "content-type"),
      content_length: req_header(conn, "content-length"),
      body: body,
      json: decode_json(body)
    }
  end

  defp req_header(conn, name) do
    case Plug.Conn.get_req_header(conn, name) do
      [] -> nil
      values -> Enum.join(values, ", ")
    end
  end

  defp decode_json(""), do: nil

  defp decode_json(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _error} -> nil
    end
  end

  defp read_all(conn, body \\ "") do
    case Plug.Conn.read_body(conn, length: 65_536) do
      {:ok, chunk, conn} -> {body <> chunk, conn}
      {:more, chunk, conn} -> read_all(conn, body <> chunk)
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp refute_part_temporaries(storage_root, storage_directory) do
    book_path = Path.join(storage_root, storage_directory)
    files = File.ls!(book_path)
    assert Enum.filter(files, &String.starts_with?(&1, ".replace-")) == []
  end

  defp install_fake_clock do
    Process.put({Client, :clock_time}, 0)

    Process.put({Client, :monotonic_ms}, fn ->
      Process.get({Client, :clock_time})
    end)

    Process.put({Client, :system_time_ms}, fn ->
      Process.get({Client, :clock_time})
    end)

    Process.put({Client, :sleep}, fn milliseconds ->
      advance_fake_clock(milliseconds)
      :ok
    end)
  end

  defp advance_fake_clock(milliseconds) do
    Process.put({Client, :clock_time}, Process.get({Client, :clock_time}) + milliseconds)
  end
end
