defmodule SoundShelf.Library.ImportWorker do
  @moduledoc """
  Runs one accepted upload from its staged source to a published, verified
  master.

  The worker is a plain Oban worker on the `imports` queue. Its job arguments
  carry nothing but the audiobook ID. The source path, the storage root and
  every other technical setting come from the record and from the server's
  own configuration, never from the job.

  The run branches on the source kind of the record. An upload owns its
  staged source from the start and keeps it. An HLS import owns no source
  when it is accepted: the worker acquires the recording with the existing
  standalone producer, outside every database transaction, records the
  acquired source through the library's own private action and then calls
  the same preparation, publication, ready commit and cleanup as an upload.
  There is one preparation path, one publication path and one cleanup path;
  the source kind only decides where the source comes from.

  The recorded source of an HLS import is reused when it is still there, so
  a retry after a failed preparation does not acquire the recording again.
  A published master is verified against the retained source of the record:
  that baseline is never replaced, the recording is never acquired under an
  existing master and the identity of the master stays stable. When the
  retained baseline is missing, the verification fails safely and everything
  stays as it is. The producer owns the attempt it makes: it removes its own
  scratch and its own failed source and it keeps the reservation.

  The run is linear. It reloads the audiobook by ID and then follows the
  record's own state:

  - A failed audiobook is never started. Only the guarded retry action starts
    a failed audiobook.
  - A ready audiobook is already the committed verification decision. The
    worker resolves its owned master and finishes the pending targeted
    cleanup. It never encodes again and never downgrades the record. When the
    master is unavailable, the remaining source is kept.
  - A processing audiobook is prepared, verified, published, marked ready and
    only then cleaned up.

  For a processing audiobook the worker first looks for the book's
  deterministic master, even when the record does not name one yet. An
  existing master is verified in full against the retained source and the
  book's immutable metadata, and is then reused without a new encode. A
  foreign, symlinked or otherwise invalid master is an actionable failure: it
  is never overwritten, never deleted and never silently accepted.

  When no master exists, the worker records its preparing activity, prepares
  a candidate from the retained source with the book's approved metadata,
  and records its verifying activity immediately before the real verification
  through the media module's trusted per-call callback. A practical
  unsupported artwork case produces a separate artwork warning through the
  library's own action; it never changes the audio result. The verified
  candidate is published as the book's master, and the audiobook is marked
  ready.

  Every failure before the ready commit keeps the source: a failed
  verification, a failed publication and a failed ready update all leave the
  staged source in place. The next ordinary attempt verifies and reuses the
  published master instead of encoding again.

  Only after the verified master and the ready commit does the worker clean
  up. The known candidate and the known source are removed through the
  storage module's targeted cleanup, and the retained source reference is
  cleared with the library's ready-only action. A refused cleanup or a
  refused clear produces a bounded warning and a successful job: the master
  stays usable and the source reference stays until a later attempt removes
  it. An unexpected failure of the cleanup is handled the same way: the job
  stays successful, the source reference is kept when the deletion is
  uncertain, and the failure is reported as a bounded warning. Nothing else
  is ever removed. There is no sweep, no adoption of unknown files and no
  deletion of anything the worker did not create.

  The worker never changes the audiobook's identity, its approved metadata or
  its directory. It reports only fixed safe reasons, and a raw diagnostic
  never reaches the record, the log or the job.
  """

  # An active job is one the queue still owns: available, scheduled,
  # executing, retryable or suspended. The period is infinite, so an active
  # job blocks a second one for as long as it is active.
  use Oban.Worker,
    queue: :imports,
    max_attempts: 3,
    unique: [
      fields: [:args, :queue, :worker],
      keys: [:audiobook_id],
      period: :infinity,
      states: :incomplete
    ]

  alias SoundShelf.Audio
  alias SoundShelf.HLS
  alias SoundShelf.Library
  alias SoundShelf.Library.ImportProgress
  alias SoundShelf.Media
  alias SoundShelf.Media.Cover
  alias SoundShelf.Storage
  alias SoundShelf.Storage.CandidateAttempt
  alias SoundShelf.Storage.Source

  require Logger

  # The whole worker has a finite deadline. It leaves room for the ordinary
  # preparation path, which uses three separate six-hour invocations.
  @default_timeout 20 * 60 * 60 * 1_000

  # The seven atoms of the shared source-verification gate. The gate has
  # exactly two consumers and the preparation is always its candidate phase,
  # so a gate failure of the preparation is tagged structurally for the
  # context-aware message projection; every other failure passes through
  # untouched.
  @candidate_gate_atoms [
    :decode_failed,
    :duration_mismatch,
    :metadata_mismatch,
    :chapter_mismatch,
    :artwork_mismatch,
    :loudness_out_of_range,
    :true_peak_too_high
  ]

  @impl Oban.Worker
  def perform(%Oban.Job{} = job), do: perform(job, [])

  @doc """
  Runs the job with trusted per-call options.

  The job arguments carry nothing but the audiobook ID. The options are
  application code for this call, never job arguments: the `:root` is the
  storage root, `:media_opts` are the media module's own technical options,
  `:hls_opts` are the producer's own technical options, `:deletion` is a
  narrow seam for the checked deletions, `:checkpoint_writer` is the narrow
  milestone-observation seam, and `:before_cleanup` is a narrow callback
  that runs after the ready commit and before anything is removed. The
  callback returns `:ok` or `{:error, reason}`, and an error keeps the
  source. The checkpoint seam is trusted application code for this call;
  production writes the private Ash observation.
  """
  def perform(%Oban.Job{args: %{"audiobook_id" => audiobook_id} = args} = job, opts)
      when is_binary(audiobook_id) and map_size(args) == 1 do
    opts = execution_identity_options(job, opts)
    import_audiobook(audiobook_id, progress_options(opts, audiobook_id, job))
  end

  def perform(%Oban.Job{}, _opts), do: {:error, :invalid_arguments}

  # The trusted execution identity comes only from the persisted Oban job
  # this process is performing. A direct call can supply a complete identity
  # in trusted per-call options; an incomplete identity merely disables the
  # observational write.
  defp execution_identity_options(
         %Oban.Job{id: job_id, attempt: attempt, attempted_at: attempted_at},
         opts
       ) do
    identity = %{job_id: job_id, attempt: attempt, attempted_at: attempted_at}

    if valid_identity?(identity) do
      Keyword.put(opts, :import_identity, identity)
    else
      Keyword.delete(opts, :import_identity)
    end
  end

  # The live progress binding of one executing Oban attempt. The exact
  # identity the queue owns — job, attempt and attempt time — keys every
  # observation of this run, and this worker process proves the attempt
  # still executes. A synthetic job and a direct `import_audiobook/2` call
  # carry no executing identity and project nothing.
  defp progress_options(opts, audiobook_id, job) do
    case execution_key(audiobook_id, job) do
      nil ->
        opts

      key ->
        worker = self()

        Keyword.put(opts, :on_progress, &ImportProgress.report(key, &1, &2, worker, &3))
    end
  end

  defp execution_key(audiobook_id, %Oban.Job{
         state: "executing",
         id: job_id,
         attempt: attempt,
         attempted_at: attempted_at
       })
       when is_integer(job_id) and is_integer(attempt) and not is_nil(attempted_at) do
    {audiobook_id, job_id, attempt, attempted_at}
  end

  defp execution_key(_audiobook_id, _job), do: nil

  @impl Oban.Worker
  def timeout(%Oban.Job{}) do
    :sound_shelf
    |> Application.get_env(__MODULE__, [])
    |> Keyword.get(:timeout, @default_timeout)
  end

  @doc """
  Imports one audiobook with trusted per-call options.

  The options are application code for this call, never job arguments. The
  `:root` is the storage root, `:media_opts` are the media module's own
  technical options, and `:before_cleanup` is a narrow callback that runs
  after the ready commit and before anything is removed. The callback returns
  `:ok` or `{:error, reason}`, and an error keeps the source.
  """
  @spec import_audiobook(String.t(), keyword()) ::
          :ok | {:error, atom() | {:candidate, atom()}}
  def import_audiobook(audiobook_id, opts \\ []) do
    case Library.get_audiobook(audiobook_id) do
      {:ok, record} -> import_record(record, opts)
      {:error, _error} -> {:error, :unknown_audiobook}
    end
  end

  defp import_record(record, opts) do
    case record.state do
      :ready -> reuse_ready(record, opts)
      :processing -> import_processing(record, opts)
      :failed -> :ok
      _other -> {:error, :unknown_state}
    end
  end

  # A ready audiobook is the committed verification decision. The worker
  # resolves its owned master and finishes the pending targeted cleanup. It
  # never encodes again and never downgrades the record.
  defp reuse_ready(record, opts) do
    case resolve_master(record, record.master_path, opts) do
      {:ok, _path} ->
        cleanup(record, source_reference(record), nil, opts)
        :ok

      {:error, reason} ->
        # The master is unavailable, so the remaining source is kept and the
        # record stays ready.
        warning("master_unavailable", record.id, reason)
        :ok
    end
  end

  # A processing audiobook is prepared, verified, published and marked ready.
  # The source kind decides where its source comes from; the preparation, the
  # publication, the ready commit and the cleanup are the same either way.
  defp import_processing(record, opts) do
    case record.acquisition_kind do
      :hls -> import_hls(record, opts)
      _upload -> import_upload(record, opts)
    end
  end

  # An upload keeps its own staged source. Nothing about it changes.
  defp import_upload(record, opts) do
    reference = source_reference(record)
    metadata = metadata(record)

    case existing_master(record, reference, opts) do
      {:ok, _master_reference} ->
        verify_master(record, reference, metadata, :checking_existing, opts)

      {:error, :master_missing} ->
        prepare_and_publish(record, reference, metadata, opts)

      {:error, reason} ->
        # A foreign, symlinked or otherwise invalid master is an actionable
        # failure. It is never overwritten, deleted or silently accepted.
        {:error, reason}
    end
  end

  # An HLS import acquires its recording when it has to, and then calls the
  # same preparation, publication and cleanup as an upload.
  #
  # A published master is resolved first, so a rerun after a failed ready
  # update verifies and reuses that master instead of acquiring the recording
  # again. The verification uses the retained source of the record: the
  # baseline of a published master is never replaced, the recording is never
  # acquired under an existing master and the master keeps its identity.
  # When the retained baseline is missing or no longer resolvable, the
  # verification fails safely and the master, the source reference and the
  # record stay as they are, for a person to inspect.
  defp import_hls(record, opts) do
    metadata = metadata(record)

    case hls_master(record, opts) do
      {:ok, _master} ->
        verify_master(record, source_reference(record), metadata, :checking_existing, opts)

      {:error, :master_missing} ->
        # No master is published, so the recording is acquired when it is
        # needed and the ordinary path prepares and publishes it.
        with {:ok, source} <- hls_source(record, opts) do
          prepare_and_publish(record, source, metadata, opts)
        end

      {:error, reason} ->
        # A foreign, symlinked or otherwise invalid master is an actionable
        # failure. It is never overwritten, deleted or silently accepted.
        {:error, reason}
    end
  end

  # The book's deterministic master, when the record already knows the format
  # of its source. Without a source there is no master yet: the name of the
  # master follows the codec of the source. This resolves the master; it does
  # not verify it. The verification is the media module's, against the
  # retained source of the record.
  defp hls_master(record, opts) do
    case source_reference(record) do
      %{source_path: path} = reference when is_binary(path) ->
        with {:ok, master_reference} <- Storage.expected_master_path(reference, record.title) do
          resolve_master(record, master_reference, opts)
        end

      _no_source ->
        {:error, :master_missing}
    end
  end

  # The source of an HLS import when no master is published: the retained
  # source when it is still there, a new acquisition when it is absent or no
  # longer resolves. This is the only place that acquires the recording.
  defp hls_source(record, opts) do
    case retained_source(record, opts) do
      {:ok, reference} -> {:ok, reference}
      {:error, :source_unavailable} -> acquire_hls_source(record, opts)
    end
  end

  # The retained source of the record, when it is still there. It never
  # acquires anything: the baseline of a published master is the source the
  # master was prepared from, and it is never replaced under a master.
  defp retained_source(record, opts) do
    case source_reference(record) do
      %{source_path: path} = reference when is_binary(path) ->
        case Storage.resolve_source(reference, storage_options(opts)) do
          {:ok, _absolute} -> {:ok, reference}
          {:error, _reason} -> {:error, :source_unavailable}
        end

      _no_source ->
        {:error, :source_unavailable}
    end
  end

  # The recording is acquired outside every database transaction. The
  # acquired source is recorded before it is used, so the source of a
  # processing audiobook is always the source the preparation reads.
  defp acquire_hls_source(record, opts) do
    with :ok <- record_activity(record, :acquiring, opts),
         :ok <- record_import_stage(record, :acquiring, opts),
         {:ok, reference} <- acquire_recording(record, opts),
         :ok <- record_hls_source(record, reference) do
      {:ok, reference}
    end
  end

  # The producer owns the attempt: it removes its own scratch and its own
  # failed source and it keeps the reservation. Its reason becomes one fixed,
  # safe reason, so no URL, host, key, token or path ever reaches the record,
  # the log or the job.
  defp acquire_recording(record, opts) do
    reserved = reservation(record)

    case HLS.acquire(reserved, record.playlist_url, hls_options(opts)) do
      {:ok, reference} -> {:ok, reference}
      {:error, reason} -> {:error, acquisition_reason(reason)}
    end
  end

  # The producer's own reason becomes one fixed, safe reason, so no URL,
  # host, key, token or path ever reaches the record, the log or the job. A
  # missing storage root keeps its own allowlisted reason, because it is an
  # operator problem and not a failure of the recording.
  defp acquisition_reason(:storage_not_configured), do: :storage_not_configured

  defp acquisition_reason(reason) do
    if reason in [
         :unsupported_playlist,
         :unsupported_url,
         :unsupported_codec,
         :unsupported_payload
       ] do
      :acquisition_unsupported
    else
      :acquisition_failed
    end
  end

  # The acquired source is recorded through the library's own private action.
  # A refused write is not an ordinary failure: the source may be referenced
  # already, so it is never removed here and the attempt stays behind.
  defp record_hls_source(record, reference) do
    case Library.record_hls_source(record, %{}, private_arguments: %{source_reference: reference}) do
      {:ok, _record} -> :ok
      {:error, _error} -> {:error, :source_not_recorded}
    end
  end

  # The trusted reservation of the record: its own identity and its own
  # directory. The producer allocates its source attempt beneath it.
  defp reservation(record) do
    %{audiobook_id: record.id, storage_directory: record.storage_directory}
  end

  # The book's deterministic master, whether or not the record names one.
  defp existing_master(record, reference, opts) do
    with {:ok, master_reference} <- Storage.expected_master_path(reference, record.title),
         {:ok, _path} <- resolve_master(record, master_reference, opts) do
      {:ok, master_reference}
    end
  end

  # An existing master is verified in full against the retained source and
  # the book's immutable metadata, and is then reused without a new encode.
  defp verify_master(record, reference, metadata, stage, opts) do
    :ok = record_import_stage(record, stage, opts)
    callback = fn -> record_activity(record, :verifying, opts) end

    case Keyword.fetch(opts, :cover_outcome) do
      {:ok, _current_outcome} ->
        verify_existing_master(record, reference, metadata, nil, callback, opts)

      :error ->
        case Cover.verification_path(record, opts) do
          {:error, :cover_unavailable} ->
            {:error, :cover_unavailable}

          supplied_cover ->
            verify_existing_master(record, reference, metadata, supplied_cover, callback, opts)
        end
    end
  end

  defp verify_existing_master(record, reference, metadata, supplied_cover, callback, opts) do
    cover_outcome = Keyword.get(opts, :cover_outcome)

    case cover_outcome do
      {:fallback, cover, warning} ->
        verify_master_outcome(record, reference, metadata, nil, callback, opts, {cover, warning})

      :original_artwork ->
        verify_master_outcome(record, reference, metadata, nil, callback, opts, nil)

      {:replacement, cover} ->
        case cover_path({:ok, cover}, opts) do
          path when is_binary(path) ->
            verify_master_outcome(record, reference, metadata, path, callback, opts, nil)

          _unavailable ->
            {:error, :cover_unavailable}
        end

      _no_current_outcome ->
        verify_or_recover_fallback(record, reference, metadata, supplied_cover, callback, opts)
    end
  end

  defp verify_or_recover_fallback(record, reference, metadata, supplied_cover, callback, opts) do
    case verify_master_media(reference, metadata, supplied_cover, callback, opts) do
      {:error, :artwork_mismatch} when is_binary(supplied_cover) ->
        verify_original_art_fallback(
          record,
          reference,
          metadata,
          supplied_cover,
          callback,
          opts
        )

      {:ok, verified} ->
        finish_verified_master(record, reference, verified, supplied_cover, nil, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp verify_original_art_fallback(record, reference, metadata, supplied_cover, callback, opts) do
    if source_has_artwork?(reference, opts) do
      with {:ok, verified} <- verify_master_media(reference, metadata, nil, callback, opts) do
        persist_fallback_outcome(record, reference, supplied_cover, verified, opts)
      end
    else
      {:error, :artwork_mismatch}
    end
  end

  defp verify_master_outcome(
         record,
         reference,
         metadata,
         supplied_cover,
         callback,
         opts,
         fallback
       ) do
    with {:ok, verified} <-
           verify_master_media(reference, metadata, supplied_cover, callback, opts) do
      finish_verified_master(record, reference, verified, supplied_cover, fallback, opts)
    end
  end

  defp persist_fallback_outcome(record, reference, supplied_cover, verified, opts) do
    cover = cover_reference_for_path(record, supplied_cover)
    warning = "supplied cover could not be embedded; existing artwork was retained"
    finish_verified_master(record, reference, verified, supplied_cover, {cover, warning}, opts)
  end

  defp finish_verified_master(record, reference, verified, supplied_cover, fallback, opts) do
    case fallback do
      {cover, warning} when is_map(cover) ->
        record_cover_result(record, {:ok, cover}, warning, opts)

      _no_fallback ->
        persist_recovered_cover(record, supplied_cover, opts)
    end

    with :ok <- record_warning(record, verified.artwork_warning, opts) do
      finish(record, reference, Keyword.get(opts, :prepared), verified.master_reference, opts)
    end
  end

  defp verify_master_media(reference, metadata, supplied_cover, callback, opts) do
    media_opts = media_options(opts, callback, supplied_cover)
    Media.verify_published_master(reference, metadata, media_opts)
  end

  defp source_has_artwork?(reference, opts) do
    with {:ok, source} <- Storage.resolve_source(reference, storage_options(opts)),
         {:ok, %{artwork: [_picture | _rest]}} <- Audio.probe(source) do
      true
    else
      _no_source_artwork -> false
    end
  end

  defp cover_reference_for_path(record, path) do
    extension = Path.extname(path)

    %Storage.Cover{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      cover_path: record.storage_directory <> "/cover" <> extension
    }
  end

  defp prepare_and_publish(record, reference, metadata, opts) do
    with :ok <- record_activity(record, :preparing, opts),
         :ok <- record_import_stage(record, :preparing, opts),
         cover <- Cover.obtain(record, reference, opts),
         :ok <- record_cover_result(record, cover, nil, opts),
         {:ok, prepared} <- prepare_source(record, reference, metadata, opts),
         {:ok, {prepared, cover_warning}} <-
           embed_cover(record, reference, prepared, cover, opts),
         opts = cover_reference_options(cover, cover_warning, opts),
         opts = cover_outcome_options(cover, cover_warning, opts),
         :ok <- record_cover_result(record, cover, cover_warning, opts),
         :ok <- record_warning(record, prepared.artwork_warning, opts) do
      publish_and_ready(record, reference, metadata, prepared, opts)
    end
  end

  defp prepare_source(record, reference, metadata, opts) do
    callback = fn ->
      with :ok <- record_activity(record, :verifying, opts) do
        record_import_stage(record, :checking_candidate, opts)
      end
    end

    before_encode = fn -> record_import_stage(record, :encoding, opts) end

    media_opts =
      opts
      |> media_options(callback, nil)
      |> Keyword.put(:before_encode, before_encode)

    case Media.prepare_source(reference, metadata, media_opts) do
      {:error, reason} when reason in @candidate_gate_atoms -> {:error, {:candidate, reason}}
      outcome -> outcome
    end
  end

  defp embed_cover(record, reference, prepared, {:ok, _cover} = result, opts) do
    case cover_path(result, opts) do
      path when is_binary(path) ->
        callback = fn -> record_activity(record, :verifying, opts) end

        case Media.embed_cover(
               reference,
               prepared,
               path,
               media_options(opts, callback, nil)
             ) do
          {:ok, embedded} ->
            {:ok, {embedded, nil}}

          {:error, :post_replace_sync_failed} ->
            # The replacement already carries the supplied artwork: only its
            # durability is uncertain. It must never be published — the
            # fallback would verify it against the original artwork it no
            # longer carries — and it must never be reused, so the attempt
            # is discarded and the run stops before publication. The error
            # fails the import; the retry reprepares from the retained
            # source.
            discard_candidate(prepared, reference, opts)
            {:error, :post_replace_sync_failed}

          {:error, _reason} ->
            {:ok, {prepared, "supplied cover could not be embedded; existing artwork was retained"}}
        end

      _invalid_cover ->
        {:ok, {prepared, "supplied cover could not be embedded; existing artwork was retained"}}
    end
  end

  defp embed_cover(_record, _reference, prepared, _cover_result, _opts),
    do: {:ok, {prepared, nil}}

  defp cover_path({:ok, %{cover_path: _path} = cover}, opts) do
    case Storage.resolve_cover(cover, storage_options(opts)) do
      {:ok, absolute} -> absolute
      {:error, _reason} -> nil
    end
  end

  defp cover_path(_result, _opts), do: nil

  defp persist_recovered_cover(
         %{cover_path: nil, cover_error: nil, cover_image_url: url} = record,
         path,
         opts
       )
       when is_binary(url) and is_binary(path) do
    extension = Path.extname(path)

    cover = %Storage.Cover{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      cover_path: record.storage_directory <> "/cover" <> extension
    }

    record_cover_result(record, {:ok, cover}, nil, opts)
  end

  defp persist_recovered_cover(_record, _path, _opts), do: :ok

  defp cover_reference_options({:ok, cover}, nil, opts),
    do: Keyword.put(opts, :cover_reference, cover)

  defp cover_reference_options(_cover, _warning, opts), do: opts

  defp cover_outcome_options({:ok, cover}, nil, opts),
    do: Keyword.put(opts, :cover_outcome, {:replacement, cover})

  defp cover_outcome_options({:ok, cover}, warning, opts) when is_binary(warning),
    do: Keyword.put(opts, :cover_outcome, {:fallback, cover, warning})

  defp cover_outcome_options({:error, _reason}, _warning, opts),
    do: Keyword.put(opts, :cover_outcome, :original_artwork)

  defp cover_outcome_options(_cover, _warning, opts), do: opts

  defp record_cover_result(_record, {:ok, nil}, _warning, _opts), do: :ok

  defp record_cover_result(record, {:ok, cover}, warning, _opts),
    do: persist_cover_result(record, cover.cover_path, warning)

  defp record_cover_result(record, {:error, _reason}, _warning, _opts),
    do: persist_cover_result(record, nil, "supplied cover could not be fetched")

  defp persist_cover_result(record, path, warning) do
    error = warning || if(record.cover_image_url, do: nil, else: record.cover_error)

    case Library.record_cover_result(record, %{}, private_arguments: %{cover_path: path, cover_error: error}) do
      {:ok, _updated} ->
        :ok

      {:error, _error} ->
        warning("cover_result_persistence_failed", record.id, :refused)
        :ok
    end
  end

  defp publish_and_ready(record, reference, metadata, prepared, opts) do
    :ok = record_import_stage(record, :publishing, opts)
    publication = publication(reference, prepared)

    case Storage.publish_master(publication, record.title, storage_options(opts)) do
      {:ok, %{master_path: _master_reference}} ->
        case Library.get_audiobook(record.id) do
          {:ok, persisted} ->
            verify_master(
              persisted,
              reference,
              metadata,
              :checking_published,
              Keyword.put(opts, :prepared, prepared)
            )

          {:error, _error} ->
            {:error, :audiobook_unavailable}
        end

      {:error, :master_exists} ->
        # Another attempt published the same master first, so the master is
        # verified in full before it is reused.
        with :ok <- verify_master(record, reference, metadata, :checking_existing, opts) do
          discard_candidate(prepared, reference, opts)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The ready commit is the point where the import has succeeded. Everything
  # after it is best effort.
  defp finish(record, reference, prepared, master_reference, opts) do
    case Library.mark_ready(record, %{}, private_arguments: %{master_path: master_reference}) do
      {:ok, ready} ->
        cleanup(ready, reference, prepared, opts)
        :ok

      {:error, _error} ->
        # The master stays published and the source stays. The next ordinary
        # attempt verifies the published master and reuses it.
        {:error, :ready_failed}
    end
  end

  # The cleanup runs only after the verified master and the ready commit.
  # Returned failures stay bounded and keep the job successful: the master
  # is published and the record is ready, so a cleanup refusal must not
  # fail the job or downgrade the record. A raised failure is unexpected:
  # the attempt fails and Oban retries, which re-enters through
  # reuse_ready since the record is already ready.
  defp cleanup(ready, reference, prepared, opts) do
    case inspect_cleanup(opts) do
      :ok ->
        discard_candidate(prepared, reference, opts)
        cleanup_source(ready, reference, opts)
        :ok

      {:error, reason} ->
        warning("cleanup_inspection_failed", ready.id, reason)
        :ok
    end
  end

  # The trusted per-call seam runs after the ready commit and before
  # anything is removed, so a test can inspect the published master while
  # the original source still exists. A raised failure of the seam is a
  # bug in trusted code: it fails the attempt instead of being logged as
  # a routine cleanup refusal.
  defp inspect_cleanup(opts) do
    case Keyword.get(opts, :before_cleanup) do
      nil -> :ok
      callback when is_function(callback, 0) -> invoke(callback)
      _invalid -> {:error, :invalid_callback}
    end
  end

  defp invoke(callback) do
    case callback.() do
      :ok -> :ok
      {:error, reason} when is_atom(reason) -> {:error, reason}
      _other -> {:error, :cleanup_inspection_failed}
    end
  end

  # The known candidate is removed through the storage module's targeted
  # cleanup. It never touches the source or the published master. A
  # returned failure leaves the candidate behind and keeps the job
  # successful; a raised failure is a bug and fails the attempt.
  defp discard_candidate(nil, _reference, _opts), do: :ok

  defp discard_candidate(prepared, reference, opts) do
    attempt = %CandidateAttempt{
      source: reference,
      attempt_directory: Path.dirname(prepared.candidate_reference),
      candidate_reference: prepared.candidate_reference
    }

    case deletion(
           :candidate,
           fn -> Storage.discard_candidate_attempt(attempt, storage_options(opts)) end,
           opts
         ) do
      :ok -> :ok
      {:error, reason} -> warning("candidate_cleanup_failed", reference.audiobook_id, reason)
    end
  end

  # The staged source is removed through the storage module's targeted
  # cleanup. The reference is cleared only after the checked deletion, or
  # after the source was already absent. An unexpected failure leaves the
  # source in place, so the reference is kept.
  defp cleanup_source(record, reference, opts) do
    case source_format(reference) do
      nil ->
        :ok

      format ->
        case discard_source(reference, format, opts) do
          :ok -> clear_source(record)
          {:error, reason} -> warning("source_cleanup_failed", record.id, reason)
        end
    end
  end

  defp discard_source(reference, format, opts) do
    deletion(
      :source,
      fn -> Storage.discard_source_attempt(reference, format, storage_options(opts)) end,
      opts
    )
  end

  defp clear_source(record) do
    case Library.clear_upload_source(record) do
      {:ok, _cleared} -> :ok
      {:error, _error} -> warning("source_clear_failed", record.id, :refused)
    end
  end

  # The checked deletions of the known candidate and the known staged
  # source. Both go through the storage module's targeted cleanup.
  #
  # The narrow per-call seam replaces the deletion itself, in the style of
  # the storage module's own per-call seams, so trusted test code can
  # exercise an unexpected failure of one deletion. Production always uses
  # the storage module's own cleanups; the seam is never a job argument and
  # never a global.
  defp deletion(kind, operation, opts) do
    case Keyword.get(opts, :deletion) do
      nil ->
        operation.()

      seam when is_function(seam, 2) ->
        seam.(kind, operation)

      _invalid ->
        {:error, :invalid_seam}
    end
  end

  # A stage observation is evidence for presentation only. A refused write
  # is bounded and never changes the media outcome; an unexpected raised
  # failure remains a bug in trusted code and follows the ordinary attempt
  # handling. Without a complete persisted Oban identity there is simply no
  # observation.
  defp record_import_stage(record, stage, opts) do
    case Keyword.get(opts, :import_identity) do
      %{job_id: _job_id, attempt: _attempt, attempted_at: _attempted_at} = identity ->
        if valid_identity?(identity) do
          record_observation(record, stage, identity, opts)
        else
          :ok
        end

      _incomplete ->
        :ok
    end
  end

  defp record_observation(record, stage, identity, opts) do
    case Keyword.get(opts, :checkpoint_writer, &write_checkpoint/3) do
      writer when is_function(writer, 3) ->
        case writer.(record, stage, identity) do
          :ok ->
            :ok

          _refused ->
            warning("stage_observation_refused", record.id, :refused)
            :ok
        end

      _invalid ->
        warning("stage_observation_refused", record.id, :invalid_seam)
        :ok
    end
  end

  defp write_checkpoint(record, stage, identity) do
    private_arguments = Map.put(identity, :stage, stage)

    with {:ok, _record} <-
           Library.record_import_stage(record, %{}, private_arguments: private_arguments) do
      :ok
    end
  end

  defp valid_identity?(%{job_id: job_id, attempt: attempt, attempted_at: attempted_at}) do
    is_integer(job_id) and job_id > 0 and is_integer(attempt) and attempt > 0 and
      match?(
        %DateTime{microsecond: {_microsecond, 6}, utc_offset: 0, std_offset: 0},
        attempted_at
      )
  end

  defp record_activity(record, activity, _opts) do
    case Library.record_activity(record, %{}, private_arguments: %{activity: activity}) do
      {:ok, _record} -> :ok
      {:error, _error} -> {:error, :activity_failed}
    end
  end

  defp record_warning(_record, nil, _opts), do: :ok

  defp record_warning(record, cover_error, _opts) do
    case Library.record_artwork_warning(record, %{}, private_arguments: %{cover_error: cover_error}) do
      {:ok, _record} ->
        :ok

      {:error, _error} ->
        warning("artwork_warning_persistence_failed", record.id, :refused)
        :ok
    end
  end

  defp resolve_master(record, master_reference, opts) do
    owned = master(record, master_reference)

    Storage.resolve_master(owned, storage_options(opts))
  end

  defp master(record, master_reference) do
    %Storage.Master{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      master_path: master_reference
    }
  end

  defp source_reference(record) do
    %Source{
      audiobook_id: record.id,
      storage_directory: record.storage_directory,
      source_path: record.upload_path
    }
  end

  # The publication carries the validated source reference and the relative
  # candidate reference.
  defp publication(reference, prepared) do
    %CandidateAttempt{
      source: reference,
      attempt_directory: Path.dirname(prepared.candidate_reference),
      candidate_reference: prepared.candidate_reference
    }
  end

  # The approved metadata of the record. The entered title and author always
  # win, the supplied series and source URL become the album and comment
  # tags, and a source URL stays metadata: it is never a fetch target.
  defp metadata(record) do
    %{
      title: record.title,
      author: record.author,
      series: record.series,
      source_url: record.source_url
    }
  end

  defp source_format(%Source{source_path: source_path}) when is_binary(source_path) do
    case Path.extname(source_path) do
      ".mp3" -> :mp3
      ".m4a" -> :m4a
      _extension -> nil
    end
  end

  defp source_format(_reference), do: nil

  # The storage root comes from the worker's own option. Without it the
  # storage module uses the configured root.
  defp storage_options(opts) do
    case Keyword.get(opts, :root) do
      root when is_binary(root) -> [root: root]
      _root -> []
    end
  end

  # The producer needs an explicit root, so the effective root of this call
  # is named here: the per-call root of the worker first, the application's
  # own configured root otherwise. There is no other root and no environment
  # switch of its own.
  defp storage_root(opts) do
    config = Application.get_env(:sound_shelf, Storage, [])

    case Keyword.get(opts, :root) do
      root when is_binary(root) -> root
      _root -> Keyword.get(config, :root)
    end
  end

  # The producer's own trusted options of this call. They are application
  # code for this call, never job arguments.
  defp hls_options(opts) do
    opts
    |> Keyword.get(:hls_opts, [])
    |> Keyword.put(:root, storage_root(opts))
  end

  # The media options carry the worker's own storage root, so a technical
  # option can never redirect the media module to another tree.
  defp media_options(opts, callback, supplied_cover) do
    media_opts =
      opts
      |> Keyword.get(:media_opts, [])
      |> Keyword.delete(:root)
      |> Keyword.merge(storage_options(opts))
      |> Keyword.put(:before_verification, callback)

    media_opts =
      case Keyword.get(opts, :on_progress) do
        nil -> media_opts
        on_progress -> Keyword.put(media_opts, :on_progress, on_progress)
      end

    if is_binary(supplied_cover) do
      Keyword.put(media_opts, :supplied_cover, supplied_cover)
    else
      Keyword.delete(media_opts, :supplied_cover)
    end
  end

  # The warnings stay bounded: an identifier, an event and a fixed reason. No
  # path, no raw diagnostic and no exception text is ever logged.
  defp warning(event, id, reason) when is_atom(reason) do
    Logger.warning("import_#{event} event=import_#{event} id=#{id} reason=#{reason}")
  end
end
