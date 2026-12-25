defmodule SoundShelf.Yoto.DeliveryTest do
  @moduledoc """
  Acceptance, retry and create-claim behavior of Yoto deliveries.
  """

  use SoundShelf.DataCase, async: false

  import ExUnit.CaptureLog
  import SoundShelf.Generator
  import SoundShelf.Yoto.VaultFixture, only: [install_synthetic_vault: 1]

  alias SoundShelf.Audio
  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.Media
  alias SoundShelf.MediaFixtures
  alias SoundShelf.Storage
  alias SoundShelf.Yoto
  alias SoundShelf.Yoto.Delivery
  alias SoundShelf.Yoto.Delivery.Changes.ValidateMaster
  alias SoundShelf.Yoto.DeliveryFixture

  setup :install_synthetic_vault
  setup {SoundShelf.TmpCase, :setup_tmp_dir}

  @title "The Long Book"
  @author "A. Writer"
  @pair %{access_token: "synthetic-access-token", refresh_token: "synthetic-refresh-token"}
  @scopes ["user:content:manage", "user:content:view", "offline_access"]
  @worker "SoundShelf.Yoto.DeliveryWorker"
  @import_worker "SoundShelf.Library.ImportWorker"
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]
  @terminal_states ["completed", "cancelled", "discarded"]
  @max_size_bytes 100_000_000

  @audiobook_snapshot_fields [
    :id,
    :state,
    :title,
    :author,
    :series,
    :source_url,
    :cover_image_url,
    :cover_path,
    :acquisition_kind,
    :playlist_url,
    :upload_path,
    :activity,
    :last_error,
    :cover_error,
    :storage_directory,
    :master_path
  ]

  test "delivery_topic is an Ash action that names one audiobook delivery topic", %{tmp_dir: root} do
    %{ready: ready} = ready_audiobook(root)

    assert Yoto.delivery_topic(ready.id) == {:ok, "yoto:delivery:" <> ready.id}
    assert Yoto.delivery_topic!(ready.id) == "yoto:delivery:" <> ready.id
    assert {:error, %Ash.Error.Invalid{}} = Yoto.delivery_topic("not-an-id")
  end

  test "accepts one eligible ready audiobook and enqueues its ID-only delivery job", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()
    subscribe_delivery(ready)

    assert {:ok, delivery} = accept(ready, storage_root)

    assert delivery.audiobook_id == ready.id
    assert String.at(delivery.id, 14) == "7"
    assert delivery.status == :pending
    assert delivery.failure_code == nil
    assert delivery.playlist_id == nil
    assert delivery.playlist_title == nil
    assert delivery.marked_positions_ms == nil
    assert delivery.inserted_at
    assert delivery.updated_at

    assert [job] = delivery_jobs(delivery.id)
    assert job.args == %{"delivery_id" => delivery.id}
    assert job.worker == @worker
    assert job.queue == "yoto"
    assert job.max_attempts == 1
    assert job.attempt == 0
    assert job.state == "available"
    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == ready.id
  end

  test "marked acceptance snapshots the ordered server-read positions", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _first} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, _second} =
             Library.mark_chapter(ready.id, %{position_ms: 200}, private_arguments: %{storage_root: storage_root})

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert delivery.marked_positions_ms == [100, 200]

    assert {:ok, _third} =
             Library.mark_chapter(ready.id, %{position_ms: 250}, private_arguments: %{storage_root: storage_root})

    assert Yoto.get_delivery!(delivery.id).marked_positions_ms == [100, 200]
    assert [job] = delivery_jobs(delivery.id)
    assert job.args == %{"delivery_id" => delivery.id}
  end

  test "marked acceptance without marks refuses before any row or job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:error, error} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert error_code(error) == :no_chapter_marks
    assert_no_delivery_write()
  end

  test "marked acceptance refuses while a chapter write is active", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, %{outcome: :started}} =
             Library.save_chapters(ready.id, private_arguments: %{storage_root: storage_root})

    assert {:error, error} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert error_code(error) == :chapter_conflict
    assert_no_delivery_write()
  end

  test "marked acceptance refuses a chapter operation crossing stable validation", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root, master_path: master_path} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    probe = fn path ->
      assert {:ok, %{outcome: :started}} =
               Library.save_chapters(ready.id, private_arguments: %{storage_root: storage_root})

      Audio.probe(path, format_path: Path.basename(master_path))
    end

    assert {:error, error} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root, probe: probe}
             )

    assert error_code(error) == :chapter_conflict
    assert_no_delivery_write()
  end

  test "marked acceptance succeeds after the matching chapter save", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, %{outcome: :started}} =
             Library.save_chapters(ready.id, private_arguments: %{storage_root: storage_root})

    assert :ok =
             ChapterWriteWorker.perform(%Oban.Job{args: %{"audiobook_id" => ready.id}},
               root: storage_root
             )

    # Manual worker performs do not mutate the queue row; remove the terminal
    # test artifact so the chapter state reflects the completed write.
    chapter_jobs =
      from(job in Oban.Job,
        where: job.worker == "SoundShelf.Library.ChapterWriteWorker",
        where: job.args["audiobook_id"] == ^ready.id
      )

    Repo.delete_all(chapter_jobs)

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert delivery.marked_positions_ms == [100]
  end

  test "marked acceptance refuses chapters written for another position plan", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    reference = master_reference(ready)

    assert {:ok, %{outcome: :written}} =
             Media.write_chapters(reference, [200], root: storage_root)

    assert {:error, error} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert error_code(error) == :chapter_conflict
    assert_no_delivery_write()
  end

  test "marked acceptance succeeds after matching chapters are restored away", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    reference = master_reference(ready)

    assert {:ok, %{outcome: :written}} =
             Media.write_chapters(reference, [100], root: storage_root)

    assert {:ok, %{outcome: :restored}} =
             Media.restore_original_master(reference, root: storage_root)

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert delivery.marked_positions_ms == [100]
  end

  test "marked acceptance succeeds for a matching saved AAC master", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} =
      ready_audiobook(root, extension: "m4a", codec: "aac")

    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    reference = master_reference(ready)

    assert {:ok, %{outcome: :written}} =
             Media.write_chapters(reference, [100], root: storage_root)

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    assert delivery.marked_positions_ms == [100]
  end

  test "acceptance exposes only the audiobook ID and explicit segmentation as ordinary inputs", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    action = Ash.Resource.Info.action(Delivery, :accept_delivery)
    public_arguments = Enum.filter(action.arguments, & &1.public?)

    assert action.accept == []
    assert Enum.map(public_arguments, & &1.name) == [:audiobook_id, :segmentation]

    assert {:error, error} =
             Yoto.accept_delivery(
               ready.id,
               %{
                 status: :failed,
                 failure_code: :upload_failed,
                 playlist_id: "caller-controlled",
                 playlist_title: "caller controlled"
               },
               private_arguments: %{storage_root: storage_root}
             )

    assert %Ash.Error.Invalid{} = error
    assert_no_delivery_write()
  end

  test "database constraints enforce identity, status, failure code and playlist bounds", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    other = generate(audiobook())
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    sql = """
    INSERT INTO yoto_deliveries
      (id, status, failure_code, playlist_id, playlist_title, audiobook_id, inserted_at, updated_at)
    VALUES ($1, $2, $3, $4, $5, $6, now(), now())
    """

    assert_sql_constraint(
      :duplicate_identity,
      sql,
      insert_delivery_params(ready.id),
      "yoto_deliveries_unique_audiobook_index"
    )

    assert_sql_constraint(
      :invalid_status,
      sql,
      insert_delivery_params(other.id, status: "archived"),
      "yoto_deliveries_status_known"
    )

    assert_sql_constraint(
      :invalid_failure_code,
      sql,
      insert_delivery_params(other.id, failure_code: "provider diagnostic"),
      "yoto_deliveries_failure_code_safe"
    )

    assert_sql_constraint(
      :unwritable_create_rejection,
      sql,
      insert_delivery_params(other.id, failure_code: "create_rejected"),
      "yoto_deliveries_failure_code_safe"
    )

    assert_sql_constraint(
      :playlist_id_too_long,
      sql,
      insert_delivery_params(other.id, playlist_id: String.duplicate("x", 129)),
      "yoto_deliveries_playlist_id_bounded"
    )

    assert_sql_constraint(
      :playlist_title_too_long,
      sql,
      insert_delivery_params(other.id, playlist_title: String.duplicate("x", 141)),
      "yoto_deliveries_playlist_title_bounded"
    )

    assert_sql_constraint(
      :foreign_audiobook,
      sql,
      insert_delivery_params(Ash.UUIDv7.generate()),
      "yoto_deliveries_audiobook_id_fkey"
    )

    assert delivery_count() == 1
    assert delivery_job_total(delivery.id) == 1
  end

  test "delivery eligibility is read-only and reports a non-ready book" do
    audiobook = generate(audiobook())

    assert {:ok, :not_ready} = Yoto.delivery_eligibility(audiobook.id)
    assert_no_delivery_write()
  end

  test "missing and malformed audiobook IDs are not found", %{tmp_dir: root} do
    storage_root = Path.join(root, "storage")
    connect()

    for audiobook_id <- [nil, "not-a-uuid", Ash.UUIDv7.generate()] do
      assert {:error, error} =
               Yoto.accept_delivery(audiobook_id,
                 private_arguments: %{storage_root: storage_root}
               )

      assert error_code(error) == :not_found
    end

    assert {:error, error} =
             Delivery
             |> Ash.Changeset.for_create(:accept_delivery, %{}, private_arguments: %{storage_root: storage_root})
             |> Ash.create()

    assert error_code(error) == :not_found
    assert_no_delivery_write()
  end

  test "refuses a book that is processing or failed without a row or job", %{tmp_dir: root} do
    audiobook = generate(audiobook())
    storage_root = Path.join(root, "storage")
    connect()

    assert {:error, error} =
             Yoto.accept_delivery(audiobook.id,
               private_arguments: %{storage_root: storage_root}
             )

    assert error_code(error) == :not_ready

    assert {:ok, failed} =
             Library.mark_failed(audiobook, %{}, private_arguments: %{last_error: "import failed"})

    assert {:error, error} =
             Yoto.accept_delivery(failed.id,
               private_arguments: %{storage_root: storage_root}
             )

    assert error_code(error) == :not_ready
    assert_no_delivery_write()
  end

  test "acceptance refuses missing and marked connections", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)

    assert {:error, error} = accept(ready, storage_root)
    assert error_code(error) == :not_connected

    connection = connect()
    assert {:ok, _marked} = Yoto.require_reconnection(connection)

    assert {:error, error} = accept(ready, storage_root)
    assert error_code(error) == :reconnect_required

    assert_no_delivery_write()
  end

  test "unsafe or unavailable masters are refused with the bounded master error", %{tmp_dir: root} do
    connect()

    scenarios = [
      missing: fn file, _fixture -> File.rm!(file) end,
      empty: fn file, _fixture -> File.write!(file, "") end,
      unreadable: fn file, _fixture -> File.chmod!(file, 0) end,
      foreign_owned: fn file, _fixture ->
        marker = file |> Path.dirname() |> Path.join(".sound-shelf-owner")
        File.write!(marker, "{}")
      end,
      symlinked: fn file, fixture ->
        outside = Path.join(fixture.storage_root, "outside-master.mp3")
        File.write!(outside, "not empty")
        File.rm!(file)
        File.ln_s!(outside, file)
      end
    ]

    for {scenario, manipulate} <- scenarios do
      fixture = ready_audiobook(Path.join(root, Atom.to_string(scenario)))
      file = master_file(fixture)
      manipulate.(file, fixture)

      assert {:error, error} = accept(fixture.ready, fixture.storage_root)
      assert error_code(error) == :master_unavailable
    end

    assert_no_delivery_write()
  end

  test "corrupt media uses the bounded invalid media refusal", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    connect()
    fixture |> master_file() |> File.write!("these bytes are not an mp3 stream")

    assert {:error, error} = accept(fixture.ready, fixture.storage_root)

    assert error_code(error) == :invalid_media
    assert_no_delivery_write()
  end

  test "duration boundaries and malformed probe results refuse without rounding", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    expected_path = master_file(fixture)
    connect()

    cases = [
      {{:ok, %{duration: 0.0}}, :unknown_duration},
      {{:ok, %{duration: -0.1}}, :unknown_duration},
      {{:ok, %{duration: nil}}, :unknown_duration},
      {{:ok, %{}}, :unknown_duration},
      {{:ok, %{duration: "3599.0"}}, :unknown_duration},
      {{:ok, %{duration: :nan}}, :unknown_duration},
      {{:ok, %{duration: :infinity}}, :unknown_duration},
      {{:ok, :malformed}, :unknown_duration},
      {{:error, :invalid_media}, :invalid_media},
      {{:error, :unsupported_media}, :invalid_media}
    ]

    for {result, code} <- cases do
      assert {:error, error} =
               accept(fixture.ready, fixture.storage_root, %{probe: probe_reply(result)})

      assert error_code(error) == code
      assert_received {:probe_ran, ^expected_path, false}
    end

    assert_no_delivery_write()

    # One hour and beyond is ordinary positive duration metadata now: the
    # source check accepts every numeric representation of it.
    for duration <- [3600, 3600.0, 3600.000001] do
      assert :ok =
               ValidateMaster.check_master(fixture.ready.id,
                 storage_root: fixture.storage_root,
                 probe: probe_reply({:ok, %{duration: duration}})
               )

      assert_received {:probe_ran, ^expected_path, false}
    end

    assert_no_delivery_write()

    assert {:ok, delivery} =
             accept(fixture.ready, fixture.storage_root, %{
               probe: probe_reply({:ok, %{duration: 3_660}})
             })

    assert_received {:probe_ran, ^expected_path, false}
    assert delivery_count() == 1
    assert [job] = delivery_jobs(delivery.id)
    assert job.args == %{"delivery_id" => delivery.id}
    assert delivery_worker_job_count() == 1
  end

  test "size uses the real file size with exact boundary semantics", %{tmp_dir: root} do
    connect()

    oversized = ready_audiobook(Path.join(root, "oversized"))
    write_sparse(master_file(oversized), @max_size_bytes + 1)

    assert {:error, error} =
             accept(oversized.ready, oversized.storage_root, %{
               probe: probe_reply({:ok, %{duration: 1.0}})
             })

    assert error_code(error) == :too_large
    assert_no_delivery_write()

    exact = ready_audiobook(Path.join(root, "exact"))
    write_sparse(master_file(exact), @max_size_bytes)

    assert {:ok, delivery} =
             accept(exact.ready, exact.storage_root, %{
               probe: probe_reply({:ok, %{duration: 1.0}})
             })

    assert delivery.status == :pending
    assert delivery_count() == 1
    assert delivery_worker_job_count() == 1
  end

  test "an unknown file size is a bounded master refusal before probing", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    connect()
    probe = probe_reply({:ok, %{duration: 1.0}})

    assert {:error, error} =
             accept(fixture.ready, fixture.storage_root, %{
               probe: probe,
               stat: fn _path -> {:error, :enoent} end
             })

    assert error_code(error) == :master_unavailable
    refute_received {:probe_ran, _path, _in_transaction?}
    assert_no_delivery_write()
  end

  test "a master disappearing before probing fails safely without a write", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    expected_path = master_file(fixture)
    connect()
    test_pid = self()

    probe = fn path ->
      send(test_pid, {:probe_ran, path, Repo.in_transaction?()})
      File.rm!(path)
      Audio.probe(path)
    end

    assert {:error, error} =
             accept(fixture.ready, fixture.storage_root, %{probe: probe})

    assert error_code(error) == :invalid_media
    assert_received {:probe_ran, ^expected_path, false}
    assert_no_delivery_write()
  end

  test "repeated acceptance is refused without another row or job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    assert {:error, error} = accept(ready, storage_root)

    assert error_code(error) == :duplicate
    assert delivery_count() == 1
    assert [job] = delivery_jobs(delivery.id)
    assert job.args == %{"delivery_id" => delivery.id}
  end

  test "repeated acceptance stays duplicate when the master is unavailable", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(fixture.ready, fixture.storage_root)
    fixture |> master_file() |> File.rm!()

    assert {:error, error} = accept(fixture.ready, fixture.storage_root)
    assert error_code(error) == :duplicate
    assert delivery_count() == 1
    assert delivery_job_total(delivery.id) == 1
  end

  test "repeated acceptance stays duplicate when disconnected, even for a failed row", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    finish_delivery_job(delivery.id)
    assert %{status: :failed} = mark_failed(delivery)
    Repo.query!("DELETE FROM yoto_connection")

    assert {:error, error} = accept(ready, storage_root)
    assert error_code(error) == :duplicate
    assert delivery_count() == 1
    assert delivery_job_total(delivery.id) == 1
  end

  test "repeated acceptance is refused for every persisted delivery status", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    states = [
      pending: [],
      creating: [],
      delivered: [playlist_id: "playlist-1", playlist_title: "The Long Book"],
      failed: [failure_code: :upload_failed],
      unknown: []
    ]

    for {status, fields} <- states do
      seeded = seed_delivery_state(delivery, status, fields)
      assert seeded.status == status

      assert {:error, error} = accept(ready, storage_root)
      assert error_code(error) == :duplicate
    end

    assert delivery_count() == 1
    assert delivery_job_total(delivery.id) == 1
  end

  test "a refused job insertion rolls acceptance back", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_deliveries CHECK (worker <> 'SoundShelf.Yoto.DeliveryWorker') NOT VALID"
    )

    log =
      capture_log(fn ->
        assert_raise Ash.Error.Unknown, ~r/blocked_deliveries/, fn ->
          accept(ready, storage_root)
        end
      end)

    refute log =~ "delivery_enqueue_failed"
    refute log =~ "blocked_deliveries"
    assert_no_delivery_write()
  end

  test "retry moves the same failed row back to pending and enqueues one job", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    subscribe_delivery(ready)

    assert {:ok, retried} = retry(failed, storage_root)

    assert retried.id == delivery.id
    assert retried.status == :pending
    assert retried.failure_code == nil

    assert [job] = delivery_jobs(delivery.id)
    assert job.args == %{"delivery_id" => delivery.id}
    assert job.queue == "yoto"
    assert job.max_attempts == 1
    assert job.state == "available"

    assert delivery_job_total(delivery.id) == 2
    assert_received {:yoto_delivery_changed, audiobook_id}
    assert audiobook_id == ready.id
  end

  test "terminal job history and absent job history both permit retry", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    for terminal <- @terminal_states do
      set_delivery_job_state(delivery.id, terminal)
      failed = mark_failed(delivery)

      assert {:ok, retried} = retry(failed, storage_root)
      assert retried.status == :pending
      assert active_delivery_job_total(delivery.id) == 1
    end

    assert delivery_job_total(delivery.id) == 4

    delete_delivery_jobs(delivery.id)
    failed = mark_failed(delivery)

    assert {:ok, retried} = retry(failed, storage_root)
    assert retried.status == :pending
    assert delivery_job_total(delivery.id) == 1
  end

  test "marked retry revalidates only the accepted snapshot", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)

    # A later draft edit is not part of the accepted delivery. The retry
    # keeps the exact persisted snapshot rather than rereading current marks.
    assert {:ok, _later} =
             Library.mark_chapter(ready.id, %{position_ms: 200}, private_arguments: %{storage_root: storage_root})

    assert {:ok, retried} = retry(failed, storage_root)
    assert retried.status == :pending
    assert retried.marked_positions_ms == [100]
  end

  test "marked retry refuses a malformed persisted snapshot without writing", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, _mark} =
             Library.mark_chapter(ready.id, %{position_ms: 100}, private_arguments: %{storage_root: storage_root})

    assert {:ok, delivery} =
             Yoto.accept_delivery(ready.id, %{segmentation: :marked_chapters},
               private_arguments: %{storage_root: storage_root}
             )

    finish_delivery_job(delivery.id)
    _failed = mark_failed(delivery)

    Repo.query!(
      "UPDATE yoto_deliveries SET marked_positions_ms = ARRAY[100,100]::bigint[] WHERE id::text = $1",
      [delivery.id]
    )

    tampered = Yoto.get_delivery!(delivery.id)
    assert {:error, error} = retry(tampered, storage_root)
    assert error_code(error) == :marked_chapters_do_not_fit

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert delivery_job_total(delivery.id) == 1
  end

  test "an old active job still blocks retry because uniqueness has no time window", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    failed = mark_failed(delivery)
    backdate_delivery_job(delivery.id)

    assert {:error, error} = retry(failed, storage_root)
    assert error_code(error) == :active_job

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert persisted.failure_code == :upload_failed
    assert delivery_job_total(delivery.id) == 1
  end

  test "every active job state blocks retry and preserves the failed row", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    failed = mark_failed(delivery)

    for state <- @active_states do
      set_delivery_job_state(delivery.id, state)

      assert {:error, error} = retry(failed, storage_root)
      assert error_code(error) == :active_job

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == :failed
      assert persisted.failure_code == :upload_failed
      assert [%Oban.Job{state: ^state}] = all_delivery_jobs(delivery.id)
    end

    assert delivery_job_total(delivery.id) == 1
  end

  test "retry refuses rows that are not failed", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    finish_delivery_job(delivery.id)

    for status <- [:pending, :creating, :delivered, :unknown] do
      seeded = seed_delivery_state(delivery, status)

      assert {:error, error} = retry(seeded, storage_root)
      assert %Ash.Error.Invalid{} = error

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == status
      assert delivery_job_total(delivery.id) == 1
    end
  end

  test "retry reruns media eligibility before opening the transaction", %{tmp_dir: root} do
    fixture = ready_audiobook(root)
    expected_path = master_file(fixture)
    connect()

    assert {:ok, delivery} = accept(fixture.ready, fixture.storage_root)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)

    probe = probe_reply({:ok, %{duration: 0.0}})

    assert {:error, error} = retry(failed, fixture.storage_root, %{probe: probe})

    assert error_code(error) == :unknown_duration
    assert_received {:probe_ran, ^expected_path, false}

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert persisted.failure_code == :upload_failed
    assert delivery_job_total(delivery.id) == 1
  end

  test "retry refuses when the stored connection is missing", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    Repo.query!("DELETE FROM yoto_connection")

    assert {:error, error} = retry(failed, storage_root)

    assert error_code(error) == :not_connected
    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert persisted.failure_code == :upload_failed
    assert delivery_job_total(delivery.id) == 1
  end

  test "retry refuses when the stored connection requires reconnect", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connection = connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    assert {:ok, _marked} = Yoto.require_reconnection(connection)

    assert {:error, error} = retry(failed, storage_root)

    assert error_code(error) == :reconnect_required
    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert persisted.failure_code == :upload_failed
    assert delivery_job_total(delivery.id) == 1
  end

  test "a refused job insertion rolls retry back", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    subscribe_delivery(ready)

    Repo.query!(
      "ALTER TABLE oban_jobs ADD CONSTRAINT blocked_deliveries CHECK (worker <> 'SoundShelf.Yoto.DeliveryWorker') NOT VALID"
    )

    capture_log(fn ->
      assert_raise Ash.Error.Unknown, ~r/blocked_deliveries/, fn ->
        retry(failed, storage_root)
      end
    end)

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :failed
    assert persisted.failure_code == :upload_failed

    assert [%Oban.Job{state: "discarded"}] = all_delivery_jobs(delivery.id)
    assert delivery_jobs(delivery.id) == []
    refute_received {:yoto_delivery_changed, _audiobook_id}
  end

  test "two callers that race one failed delivery create only one retry job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    parent = self()

    callers =
      for _attempt <- 1..2 do
        spawn(fn ->
          receive do
            :retry -> send(parent, {:retried, retry(failed, storage_root)})
          end
        end)
      end

    Enum.each(callers, &Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), &1))
    Enum.each(callers, &send(&1, :retry))

    results =
      for _caller <- callers do
        receive do
          {:retried, result} -> result
        after
          5_000 -> flunk("a retry caller did not finish")
        end
      end

    assert Enum.count(results, &match?({:ok, _record}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    for {:error, error} <- results do
      refute error_code(error) == :active_job
    end

    persisted = Yoto.get_delivery!(delivery.id)
    assert persisted.status == :pending
    assert persisted.failure_code == nil
    assert active_delivery_job_total(delivery.id) == 1
    assert delivery_job_total(delivery.id) == 2

    assert {:error, stale_error} = retry(failed, storage_root)
    assert %Ash.Error.Invalid{} = stale_error
  end

  test "only one caller can claim creation from pending", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, pending} = accept(ready, storage_root)

    assert {:ok, creating} = Yoto.claim_delivery_creation(pending)
    assert creating.id == pending.id
    assert creating.status == :creating

    assert {:error, error} = Yoto.claim_delivery_creation(pending)
    assert %Ash.Error.Invalid{} = error

    persisted = Yoto.get_delivery!(pending.id)
    assert persisted.status == :creating
    assert [job] = delivery_jobs(pending.id)
    assert job.queue == "yoto"
  end

  test "create claims are refused outside pending and insert no job", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, delivery} = accept(ready, storage_root)

    for status <- [:creating, :delivered, :failed, :unknown] do
      seeded = seed_delivery_state(delivery, status)

      assert {:error, error} = Yoto.claim_delivery_creation(seeded)
      assert %Ash.Error.Invalid{} = error

      persisted = Yoto.get_delivery!(delivery.id)
      assert persisted.status == status
      assert delivery_job_total(delivery.id) == 1
    end
  end

  test "concurrent create claims have exactly one winner", %{tmp_dir: root} do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()

    assert {:ok, pending} = accept(ready, storage_root)
    parent = self()

    callers =
      for _attempt <- 1..2 do
        spawn(fn ->
          receive do
            :claim -> send(parent, {:claimed, Yoto.claim_delivery_creation(pending)})
          end
        end)
      end

    Enum.each(callers, &Ecto.Adapters.SQL.Sandbox.allow(Repo, self(), &1))
    Enum.each(callers, &send(&1, :claim))

    results =
      for _caller <- callers do
        receive do
          {:claimed, result} -> result
        after
          5_000 -> flunk("a create-claim caller did not finish")
        end
      end

    assert Enum.count(results, &match?({:ok, _record}, &1)) == 1
    assert Enum.count(results, &match?({:error, _error}, &1)) == 1

    persisted = Yoto.get_delivery!(pending.id)
    assert persisted.status == :creating
    assert delivery_job_total(pending.id) == 1
  end

  test "acceptance, refusal and retry leave library state, master and import jobs unchanged", %{
    tmp_dir: root
  } do
    %{ready: ready, storage_root: storage_root} = ready_audiobook(root)
    connect()
    before = library_snapshot(ready.id, storage_root)

    assert {:ok, delivery} = accept(ready, storage_root)
    assert library_snapshot(ready.id, storage_root) == before

    assert {:error, duplicate} = accept(ready, storage_root)
    assert error_code(duplicate) == :duplicate
    assert library_snapshot(ready.id, storage_root) == before

    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)

    assert {:ok, retried} = retry(failed, storage_root)
    assert retried.id == delivery.id
    assert library_snapshot(ready.id, storage_root) == before
  end

  test "delivery controls are empty without a row and carry no queue read for stable states", %{
    tmp_dir: root
  } do
    fixture = configured_ready(root)
    ready = fixture.ready

    absent = Yoto.delivery_controls!(ready.id)
    assert absent.delivery == nil
    assert absent.job_active == nil
    assert absent.retry == nil

    connect()
    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)

    pending = Yoto.delivery_controls!(ready.id)
    assert pending.delivery.id == delivery.id
    assert pending.job_active == nil
    assert pending.retry == nil

    assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
    assert {:ok, unknown} = Yoto.mark_delivery_unknown(claimed)
    assert unknown.status == :unknown

    unknown_controls = Yoto.delivery_controls!(ready.id)
    assert unknown_controls.delivery.status == :unknown
    assert unknown_controls.job_active == nil
    assert unknown_controls.retry == nil
  end

  test "delivery controls report creating job activity without probing retry media", %{
    tmp_dir: root
  } do
    fixture = configured_ready(root)
    ready = fixture.ready
    connect()

    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)
    assert {:ok, claimed} = Yoto.claim_delivery_creation(delivery)
    assert claimed.status == :creating

    active = Yoto.delivery_controls!(ready.id)
    assert active.delivery.status == :creating
    assert active.job_active == true
    assert active.retry == nil

    finish_delivery_job(delivery.id)

    stopped = Yoto.delivery_controls!(ready.id)
    assert stopped.delivery.status == :creating
    assert stopped.job_active == false
    assert stopped.retry == nil
  end

  test "delivery controls retry availability follows every active and terminal job state", %{
    tmp_dir: root
  } do
    fixture = configured_ready(root)
    ready = fixture.ready
    connect()

    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)
    failed = mark_failed(delivery)
    assert failed.status == :failed

    for state <- @active_states do
      set_delivery_job_state(delivery.id, state)
      controls = Yoto.delivery_controls!(ready.id)
      assert controls.job_active == true
      assert controls.retry == :active_job
    end

    for state <- @terminal_states do
      set_delivery_job_state(delivery.id, state)
      controls = Yoto.delivery_controls!(ready.id)
      assert controls.job_active == false
      assert controls.retry == :available
    end

    delete_delivery_jobs(delivery.id)
    controls = Yoto.delivery_controls!(ready.id)
    assert controls.job_active == false
    assert controls.retry == :available
  end

  test "delivery controls ignore unrelated workers, queues and delivery IDs", %{tmp_dir: root} do
    fixture = configured_ready(root)
    ready = fixture.ready
    connect()

    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)
    failed = mark_failed(delivery)
    assert failed.status == :failed
    finish_delivery_job(delivery.id)

    unrelated = [
      Oban.Job.new(%{"delivery_id" => Ash.UUIDv7.generate()}, worker: @worker, queue: "yoto"),
      Oban.Job.new(%{"delivery_id" => delivery.id}, worker: @import_worker, queue: "yoto"),
      Oban.Job.new(%{"delivery_id" => delivery.id}, worker: @worker, queue: "other")
    ]

    for job <- unrelated do
      assert {:ok, _job} = Oban.insert(job)
    end

    controls = Yoto.delivery_controls!(ready.id)
    assert controls.job_active == false
    assert controls.retry == :available
  end

  test "delivery controls report connection and master refusals for retry", %{tmp_dir: root} do
    fixture = configured_ready(root)
    ready = fixture.ready

    connect()
    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    assert failed.status == :failed

    assert Yoto.delivery_controls!(ready.id).retry == :available

    assert {:ok, connection} = Yoto.current_connection()
    assert {:ok, _connection} = Yoto.require_reconnection(connection)
    assert Yoto.delivery_controls!(ready.id).retry == :reconnect_required

    # A missing or oversize owned master is a media refusal, not a hidden
    # retry opportunity. The small master bytes are restored after each case.
    master_file = Path.join(fixture.storage_root, fixture.master_path)
    master_bytes = File.read!(master_file)

    assert {:ok, _connection} =
             Yoto.save_connection(%{
               tokens: @pair,
               expires_at: ~U[2030-01-01 00:00:00Z],
               scopes: @scopes
             })

    File.rm!(master_file)
    assert Yoto.delivery_controls!(ready.id).retry == :master_unavailable

    File.write!(master_file, master_bytes)
    File.chmod!(master_file, 0o600)
    assert Yoto.delivery_controls!(ready.id).retry == :available

    write_sparse(master_file, @max_size_bytes + 1)
    assert Yoto.delivery_controls!(ready.id).retry == :too_large

    File.write!(master_file, master_bytes)
    File.chmod!(master_file, 0o600)
  end

  test "delivery controls report a missing connection before media eligibility", %{tmp_dir: root} do
    fixture = configured_ready(root)
    ready = fixture.ready
    connect()

    assert {:ok, delivery} = Yoto.accept_delivery(ready.id)
    finish_delivery_job(delivery.id)
    failed = mark_failed(delivery)
    assert failed.status == :failed

    Repo.query!("DELETE FROM yoto_connection")

    controls = Yoto.delivery_controls!(ready.id)
    assert controls.job_active == false
    assert controls.retry == :not_connected
  end

  defp configured_ready(root) do
    storage_root = DeliveryFixture.configured_storage_root()
    input_root = Path.join(root, "configured-input-#{System.unique_integer([:positive])}")
    fixture = DeliveryFixture.ready_audiobook_in_storage(storage_root, input_root)

    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf(Path.join(storage_root, fixture.ready.storage_directory))
    end)

    fixture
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

  defp accept(ready, storage_root, private_arguments \\ %{}) do
    private_arguments = Map.put(private_arguments, :storage_root, storage_root)
    Yoto.accept_delivery(ready.id, private_arguments: private_arguments)
  end

  defp retry(delivery, storage_root, private_arguments \\ %{}) do
    private_arguments = Map.put(private_arguments, :storage_root, storage_root)
    Yoto.retry_delivery(delivery, private_arguments: private_arguments)
  end

  defp ready_audiobook(root, opts \\ []) do
    storage_root = Path.join(root, "storage")
    input_root = Path.join(root, "input")
    title = "#{@title} #{System.unique_integer([:positive])}"
    extension = Keyword.get(opts, :extension, "mp3")
    codec = Keyword.get(opts, :codec, "libmp3lame")
    File.mkdir_p!(input_root)

    input = MediaFixtures.audio(input_root, extension, codec)

    assert {:ok, reference} =
             Storage.stage_upload(
               %{path: input, filename: "book.#{extension}"},
               %{author: @author, title: title},
               root: storage_root,
               max_upload_bytes: 1_000_000
             )

    assert {:ok, attempt} = Storage.allocate_candidate_attempt(reference, root: storage_root)
    File.write!(attempt.candidate_path, File.read!(input))

    assert {:ok, %{master_path: master_path}} =
             Storage.publish_master(attempt, title, root: storage_root)

    audiobook = generate(audiobook(staged_source: reference))

    assert {:ok, ready} =
             Library.mark_ready(audiobook, %{}, private_arguments: %{master_path: master_path})

    %{ready: ready, storage_root: storage_root, master_path: master_path, reference: reference}
  end

  defp master_reference(ready) do
    %SoundShelf.Storage.Master{
      audiobook_id: ready.id,
      storage_directory: ready.storage_directory,
      master_path: ready.master_path
    }
  end

  defp master_file(%{storage_root: storage_root, master_path: master_path}) do
    Path.join(storage_root, master_path)
  end

  defp subscribe_delivery(ready) do
    Phoenix.PubSub.subscribe(SoundShelf.PubSub, Yoto.delivery_topic!(ready.id))
  end

  defp probe_reply(result) do
    test_pid = self()

    fn path ->
      send(test_pid, {:probe_ran, path, Repo.in_transaction?()})
      result
    end
  end

  defp write_sparse(path, size) do
    {:ok, file} = File.open(path, [:write, :binary, :raw])
    :ok = :file.pwrite(file, size - 1, <<0>>)
    :ok = File.close(file)
    assert File.stat!(path).size == size
  end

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

  defp delete_delivery_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.delete_all(query)
  end

  defp mark_failed(delivery) do
    seed_delivery_state(delivery, :failed, failure_code: :upload_failed)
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

  defp insert_delivery_params(audiobook_id, overrides \\ []) do
    [
      Ecto.UUID.dump!(Ash.UUIDv7.generate()),
      Keyword.get(overrides, :status, "pending"),
      Keyword.get(overrides, :failure_code),
      Keyword.get(overrides, :playlist_id),
      Keyword.get(overrides, :playlist_title),
      Ecto.UUID.dump!(audiobook_id)
    ]
  end

  defp assert_sql_constraint(_savepoint, sql, params, constraint) do
    error =
      assert_raise Postgrex.Error, fn ->
        Repo.transaction(fn ->
          Repo.query!(sql, params)
        end)
      end

    assert Exception.message(error) =~ constraint
  end

  defp delivery_job_total(delivery_id) do
    delivery_id
    |> all_delivery_jobs()
    |> Enum.count()
  end

  defp active_delivery_job_total(delivery_id) do
    delivery_id
    |> delivery_jobs()
    |> Enum.count()
  end

  defp all_delivery_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id
      )

    Repo.all(query)
  end

  defp delivery_jobs(delivery_id) do
    query =
      from(job in Oban.Job,
        where:
          job.worker == ^@worker and job.args["delivery_id"] == ^delivery_id and
            job.state in ^@active_states
      )

    Repo.all(query)
  end

  defp delivery_count do
    query = from(row in "yoto_deliveries", select: count(row.id))
    Repo.one(query)
  end

  defp delivery_worker_job_count do
    query = from(job in Oban.Job, where: job.worker == ^@worker, select: count(job.id))
    Repo.one(query)
  end

  defp assert_no_delivery_write do
    assert delivery_count() == 0
    assert delivery_worker_job_count() == 0
  end

  defp library_snapshot(audiobook_id, storage_root) do
    audiobook = Library.get_audiobook!(audiobook_id)

    assert {:ok, %{outcome: :available} = download} =
             Library.master_download(audiobook_id,
               private_arguments: %{storage_root: storage_root}
             )

    %{
      record: Map.take(audiobook, @audiobook_snapshot_fields),
      master_sha256: sha256(download.path),
      download: {download.filename, download.media_type, sha256(download.path)},
      import_jobs: import_jobs(audiobook_id)
    }
  end

  defp sha256(path) do
    :crypto.hash(:sha256, File.read!(path))
  end

  defp import_jobs(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == ^@import_worker and job.args["audiobook_id"] == ^audiobook_id,
        order_by: job.id,
        select: {job.state, job.args, job.queue, job.max_attempts}
      )

    Repo.all(query)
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
