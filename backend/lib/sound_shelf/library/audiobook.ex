defmodule SoundShelf.Library.Audiobook do
  @moduledoc """
  An uploaded audiobook and the guarded lifecycle of its import.

  Approved metadata (title, author, series and the details page URL) is set
  once, when the upload is accepted. Later actions never change it.

  The accepted upload owns the identity of a staged reservation. The trusted
  caller stages the file with `SoundShelf.Storage.stage_upload/3` and passes
  the returned reference as the private `staged_source` argument. The action
  copies the reserved identity, the reserved directory and the staged source
  path into the record, so no ordinary input can choose them.

  The accepted HLS import owns the identity of a reserved reservation in the
  same way. The trusted caller reserves the identity with
  `SoundShelf.Storage.reserve_audiobook/2` and passes the returned reference
  as the private `reservation` argument of `accept_hls`. The action copies
  the reserved identity and the reserved directory into the record and it
  records the HLS acquisition kind. An HLS audiobook has no source yet: the
  recording is acquired later, by the worker, and the private
  `record_hls_source` action stores the acquired source of that audiobook
  then. The playlist URL is approved metadata: its syntax is checked at
  acceptance, but this resource never requests the playlist.

  The acceptance is transactional, and it commits the record and its import
  job together. The action's own `EnqueueImport` change inserts the job
  inside the same transaction, so a worker never finds a job without its
  record and a record without its job. The job carries nothing but the
  audiobook ID.

  The lifecycle state belongs to this resource. Only `mark_ready`,
  `mark_failed` and `retry` move it, and each transition is checked against
  the persisted state, so a caller holding a stale record cannot move an
  audiobook that already changed state.

  A deliberate `retry` of a failed audiobook starts a new import. It is
  transactional in the same way as the acceptance: the transition back to
  processing and its fresh import job commit together, so a retry never
  leaves a processing audiobook without an import. The retry clears the
  error and the activity of the failed attempt; the retained source, the
  book and the approved metadata stay untouched. An active import job for the
  same audiobook is a conflict: the retry is refused and the transition is
  rolled back, so an audiobook never owns two active imports.

  Activity is recorded only while the audiobook is processing. That check
  also reads the stored state, so a stale worker cannot write activity on an
  audiobook that already finished or failed.

  The uploaded source is kept until the audiobook is ready. `mark_ready` keeps
  the source reference, so a finished import can still be checked against it.
  The separate, ready-only `clear_upload_source` clears it once the file is
  gone. `record_attempt_error` stores the bounded error of an attempt that
  will be retried, while the audiobook is still processing. An HLS audiobook
  keeps its acquired source the same way; it only starts without one.

  The approved optional cover URL is immutable metadata. Its syntax is checked
  at acceptance, but this resource never resolves or fetches it. A private
  `record_cover_result` action stores a relative, book-owned cover reference
  and the existing cover warning independently of audio state. The warning
  survives `mark_ready`, so missing artwork never turns usable audio into a
  failure.

  File references are relative to the configured storage roots. The resource
  never touches the filesystem. Verifying a file belongs to the storage and
  media modules, and their results reach this resource only through the
  trusted internal path, the private arguments of the lifecycle actions.

  The retained source of a record lives in the `upload_path` column. That is
  the older name of the column and it stays: an upload stores its staged
  source there and an HLS audiobook stores its acquired source there. The
  database keeps the rule of each acquisition kind apart, so an upload keeps
  its source until it is ready while an HLS audiobook may start without one.

  The transient execution status of an import is read, not stored. The
  `execution_status` action reads the audiobook's own state and the import
  job the queue currently owns, and returns what the import is really
  doing. It writes nothing and creates no job.

  Every update action on a record is announced. The resource publishes
  each lifecycle change on the topic of that audiobook, so a page that
  shows the audiobook can read the backend again as soon as the record changes.
  The topic is the one this resource's `audiobook_topic` action names.
  The announcement is a hint and never a truth: the reader reads the
  record again.

  The announcement is published after the change committed. A change that
  rolled back announces nothing, so an uncommitted lifecycle is never
  announced as a committed one. The announced payload carries the id of
  the audiobook and nothing else, so no file reference and no diagnostic
  leaves the library.

  The owned ready master of an audiobook is resolved by the
  `master_download` action. It takes the audiobook ID and nothing else, so
  no caller chooses a path, a filename or a root. It reads the record's own
  state and resolves the published master through the storage module's
  checked owned-master resolution. It writes nothing and decodes nothing.
  Its result is technical file information for trusted server code, never a
  public response.

  The owned supplied cover of an audiobook is resolved by the `cover_read`
  action in the same way. It takes the audiobook ID and nothing else, and
  it resolves the recorded cover through the storage module's checked
  owned-cover resolution, whatever the audiobook's state: a saved cover is
  independent of audio readiness. Its result is technical file information
  for trusted server code, never a public response.
  """

  use Ash.Resource,
    domain: SoundShelf.Library,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine, AshJsonApi.Resource],
    notifiers: [Ash.Notifier.PubSub]

  alias Ash.Notifier.PubSub.Info
  alias SoundShelf.Library.Audiobook.Actions.CleanupOutcome
  alias SoundShelf.Library.Audiobook.Actions.CoverRead
  alias SoundShelf.Library.Audiobook.Actions.ExecutionStatus
  alias SoundShelf.Library.Audiobook.Actions.MasterDownload
  alias SoundShelf.Library.Audiobook.Actions.ProbedMaster
  alias SoundShelf.Library.Audiobook.Actions.ReadyMaster
  alias SoundShelf.Library.Audiobook.Actions.RestoreOriginal
  alias SoundShelf.Library.Audiobook.Actions.RestoreOriginalStatus
  alias SoundShelf.Library.Audiobook.Actions.SaveChapters
  alias SoundShelf.Library.Audiobook.Calculations.AudioError
  alias SoundShelf.Library.Audiobook.Calculations.CoverWarning
  alias SoundShelf.Library.Audiobook.Calculations.LibraryExecutionStatus
  alias SoundShelf.Library.Audiobook.Changes.AcceptHlsImport
  alias SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload
  alias SoundShelf.Library.Audiobook.Changes.EnqueueImport
  alias SoundShelf.Library.Audiobook.Changes.RecordHlsSource
  alias SoundShelf.Library.Audiobook.Changes.RecordImportStage
  alias SoundShelf.Library.Audiobook.Changes.ReserveHlsIdentity
  alias SoundShelf.Library.Audiobook.Validations.CoverImageURL
  alias SoundShelf.Library.Audiobook.Validations.MustBeProcessing
  alias SoundShelf.Library.Audiobook.Validations.MustBeReady
  alias SoundShelf.Library.Audiobook.Validations.PlaylistURL
  alias SoundShelf.Storage.Source

  # A canonical relative path: not absolute, no parent directory segment, no
  # current directory segment, no empty segment, no backslashes.
  @relative_path_regex ~r{\A(?![/])(?!.*//)(?!.*(?:^|/)\.(?:/|$))(?!.*(?:^|/)\.\.(?:/|$))[^\\]*[^\\/]\z}s

  @relative_path_check "COLUMN <> '' AND COLUMN !~ '^/' AND COLUMN !~ '//' AND COLUMN !~ '(^|/)[.](/|$)' AND COLUMN !~ '(^|/)[.][.](/|$)' AND position(chr(92) in COLUMN) = 0 AND COLUMN !~ '/$'"
  @storage_directory_check String.replace(@relative_path_check, "COLUMN", "storage_directory")
  @master_path_check String.replace(@relative_path_check, "COLUMN", "master_path")
  @upload_path_check String.replace(@relative_path_check, "COLUMN", "upload_path")
  @cover_path_check String.replace(@relative_path_check, "COLUMN", "cover_path")

  postgres do
    repo SoundShelf.Repo
    table "audiobooks"

    check_constraints do
      check_constraint :title,
                       "audiobooks_title_not_blank",
                       check: "btrim(title) <> ''",
                       message: "must not be blank"

      check_constraint :author,
                       "audiobooks_author_not_blank",
                       check: "btrim(author) <> ''",
                       message: "must not be blank"

      check_constraint :storage_directory,
                       "audiobooks_storage_directory_relative",
                       check: @storage_directory_check,
                       message: "must be a relative path"

      check_constraint :master_path,
                       "audiobooks_master_path_relative",
                       check: @master_path_check,
                       message: "must be a relative path"

      check_constraint :master_path,
                       "audiobooks_master_path_published",
                       check: "state <> 'ready' OR master_path IS NOT NULL",
                       message: "must be set when the audiobook is ready"

      check_constraint :upload_path,
                       "audiobooks_upload_path_relative",
                       check: @upload_path_check,
                       message: "must be a relative path"

      check_constraint :cover_image_url,
                       "audiobooks_cover_image_url_bounded",
                       check: "cover_image_url IS NULL OR length(cover_image_url) <= 2048",
                       message: "must be at most 2048 characters"

      check_constraint :cover_path,
                       "audiobooks_cover_path_relative",
                       check: @cover_path_check,
                       message: "must be a relative path"

      check_constraint :cover_path,
                       "audiobooks_cover_path_owned",
                       check:
                         "cover_path IS NULL OR left(cover_path, length(storage_directory) + 1) = storage_directory || '/'",
                       message: "must be inside the audiobook directory"

      check_constraint :state,
                       "audiobooks_state_known",
                       check: "state IN ('processing', 'ready', 'failed')",
                       message: "must be a known state"

      check_constraint :acquisition_kind,
                       "audiobooks_acquisition_kind_known",
                       check: "acquisition_kind IN ('upload', 'hls')",
                       message: "must be a known acquisition kind"

      # An upload keeps its source until it is ready. An HLS audiobook has no
      # source until its recording is acquired, so it may start without one.
      check_constraint :upload_path,
                       "audiobooks_upload_path_retained",
                       check: "acquisition_kind = 'hls' OR upload_path IS NOT NULL OR state = 'ready'",
                       message: "must be kept until the audiobook is ready"

      # The playlist URL belongs to an HLS audiobook and to nothing else.
      check_constraint :playlist_url,
                       "audiobooks_playlist_url_bounded",
                       check: "playlist_url IS NULL OR length(playlist_url) <= 2048",
                       message: "must be at most 2048 characters"

      check_constraint :playlist_url,
                       "audiobooks_playlist_url_kind",
                       check: "(acquisition_kind = 'hls') = (playlist_url IS NOT NULL)",
                       message: "must be set for an HLS audiobook and absent for an upload"

      # An acquired source belongs to the audiobook that owns it.
      check_constraint :upload_path,
                       "audiobooks_hls_source_owned",
                       check:
                         "acquisition_kind <> 'hls' OR upload_path IS NULL OR left(upload_path, length(storage_directory) + 1) = storage_directory || '/'",
                       message: "must be inside the audiobook directory"

      check_constraint :activity,
                       "audiobooks_activity_known",
                       check: "activity IS NULL OR activity IN ('acquiring', 'preparing', 'verifying')",
                       message: "must be a known activity"
    end
  end

  state_machine do
    initial_states([:processing])
    default_initial_state(:processing)

    transitions do
      transition(:mark_ready, from: [:processing], to: [:ready])
      transition(:mark_failed, from: [:processing], to: [:failed])
      transition(:retry, from: [:failed], to: [:processing])
    end
  end

  # The fixed projection of the status API: nothing else can be selected,
  # not even through a JSON:API `fields` parameter.
  @status_fields [
    :state,
    :activity,
    :audio_error,
    :cover_warning,
    :library_execution_status,
    :web_path
  ]

  json_api do
    type "audiobooks"

    show_fields(@status_fields)
    default_fields(@status_fields)

    field_names library_execution_status: :execution_status
  end

  actions do
    create :accept_upload do
      description "Accepts an approved upload and starts processing it."

      # The record and its import job commit together.
      transaction? true

      accept [:title, :author, :series, :source_url, :cover_image_url]

      validate {CoverImageURL, []} do
        where present(:cover_image_url)
      end

      argument :staged_source, :struct do
        allow_nil? false
        public? false

        constraints instance_of: Source

        description """
        The staged reservation of the upload, exactly as
        `SoundShelf.Storage.stage_upload/3` returned it: the
        `SoundShelf.Storage.Source` carrying the reserved `audiobook_id`,
        the reserved `storage_directory` and the relative `source_path` of
        the staged source. The action copies these into the record's
        identity, its directory and its retained source reference.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the rejection cleanup uses. Production leaves it
        unset and uses the configured root.
        """
      end

      change {AcceptStagedUpload, []}

      # The import job is started inside the acceptance transaction.
      change {EnqueueImport, conflict_field: :staged_source}
    end

    create :accept_hls do
      description "Accepts an approved HLS playlist and starts processing it."

      # The record and its import job commit together.
      transaction? true

      accept [:title, :author, :series, :source_url, :cover_image_url, :playlist_url]

      # The playlist URL is nullable only for uploads, so this action
      # requires it without a stricter column.
      require_attributes [:playlist_url]

      validate {CoverImageURL, []} do
        where present(:cover_image_url)
      end

      # The playlist URL is checked for its syntax only. The playlist itself
      # is requested later, by the producer, outside every transaction.
      validate {PlaylistURL, []}

      argument :reservation, :map do
        allow_nil? false
        public? false

        description """
        The reserved identity of the import, exactly as
        `SoundShelf.Storage.reserve_audiobook/2` returned it: the reserved
        `audiobook_id` and the reserved `storage_directory`. The action copies
        these into the record's identity and its directory, so no ordinary
        input can choose them.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the rejection cleanup uses. Production leaves it
        unset and uses the configured root.
        """
      end

      change {AcceptHlsImport, []}

      # The import job is started inside the acceptance transaction.
      change {EnqueueImport, conflict_field: :id}
    end

    create :accept_hls_submission do
      description "Accepts an approved HLS playlist submitted through the JSON:API route and starts processing it."

      # The record and its import job commit together.
      transaction? true

      # The submission is itself the trusted caller of the HLS acceptance:
      # the approved metadata arrives as public arguments, never as accepted
      # attributes, and the reservation is made on the server from the
      # approved title and author. Accepted attributes stay empty, so no
      # ordinary input can name an identity, a state or a directory. The
      # copies below keep every acceptance rule on the attributes
      # themselves.
      argument :title, :string do
        allow_nil? false

        description "The approved title of the audiobook."
      end

      argument :author, :string do
        allow_nil? false

        description "The approved author of the audiobook."
      end

      argument :series, :string do
        description "The approved series of the audiobook."
      end

      argument :source_url, :string do
        description "The approved details page of the audiobook."
      end

      argument :cover_image_url, :string do
        description "The approved cover URL of the audiobook."
      end

      argument :playlist_url, :string do
        allow_nil? false

        description "The approved HLS playlist URL of the import."
      end

      argument :reservation, :map do
        allow_nil? true
        public? false

        description """
        The reserved identity of the import, made on the server by
        `ReserveHlsIdentity` from the approved title and author. It is never
        ordinary input.
        """
      end

      change set_attribute(:title, arg(:title), set_when_nil?: false)
      change set_attribute(:author, arg(:author), set_when_nil?: false)
      change set_attribute(:series, arg(:series), set_when_nil?: false)
      change set_attribute(:source_url, arg(:source_url), set_when_nil?: false)
      change set_attribute(:cover_image_url, arg(:cover_image_url), set_when_nil?: false)
      change set_attribute(:playlist_url, arg(:playlist_url), set_when_nil?: false)

      validate {CoverImageURL, []} do
        where present(:cover_image_url)
      end

      # The playlist URL is checked for its syntax only, as in `accept_hls`.
      validate {PlaylistURL, []}

      # The reservation is made only for an already-valid submission, so a
      # refused submission never leaves a directory behind.
      change {ReserveHlsIdentity, []}, only_when_valid?: true

      change {AcceptHlsImport, []}

      # The import job is started inside the acceptance transaction.
      change {EnqueueImport, conflict_field: :id}
    end

    action :cleanup_rejected_upload, CleanupOutcome do
      description "Removes the staged source of an upload rejected before its acceptance transaction."

      public? false

      argument :reference, :struct do
        allow_nil? false
        public? false

        constraints instance_of: Source

        description """
        The staged reservation of the upload, exactly as
        `SoundShelf.Storage.stage_upload/3` returned it: the
        `SoundShelf.Storage.Source` of the staged source. The cleanup is
        skipped when a committed audiobook owns the source.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the cleanup uses. Production leaves it unset and
        uses the configured root.
        """
      end

      run fn input, _context ->
        outcome =
          input.arguments.reference
          |> AcceptStagedUpload.cleanup_rejected_source(root: input.arguments[:storage_root])
          |> CleanupOutcome.from_result()

        {:ok, outcome}
      end
    end

    action :cleanup_rejected_hls, CleanupOutcome do
      description "Removes the empty reservation of an HLS import rejected before its acceptance transaction."

      public? false

      argument :reservation, :map do
        allow_nil? false
        public? false

        description """
        The reserved identity of the import, exactly as
        `SoundShelf.Storage.reserve_audiobook/2` returned it. The cleanup is
        skipped when a committed audiobook owns the reservation.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the cleanup uses. Production leaves it unset and
        uses the configured root.
        """
      end

      run fn input, _context ->
        outcome =
          input.arguments.reservation
          |> AcceptHlsImport.cleanup_rejected_reservation(root: input.arguments[:storage_root])
          |> CleanupOutcome.from_result()

        {:ok, outcome}
      end
    end

    read :read do
      description "Reads one audiobook."

      primary? true
    end

    read :list do
      description "Lists audiobooks, newest first."

      pagination do
        offset? true
        required? true
        default_limit 20
        max_page_size 50
        countable false
      end

      prepare build(sort: [inserted_at: :desc, id: :desc])
    end

    update :record_activity do
      description "Records what an audiobook is currently doing."

      argument :activity, :atom do
        allow_nil? false
        public? false
        constraints one_of: [:acquiring, :preparing, :verifying]
      end

      validate {MustBeProcessing, []}

      change set_attribute(:activity, arg(:activity))
    end

    update :record_import_stage do
      description "Records the import-stage milestone one trusted Oban attempt observed."

      public? false

      # The change validates exact primitive types itself: public input is
      # already impossible, and typed arguments must not silently cast strings
      # into trusted execution identity values.
      argument :stage, :term do
        allow_nil? false
        public? false
      end

      argument :job_id, :term do
        allow_nil? false
        public? false
      end

      argument :attempt, :term do
        allow_nil? false
        public? false
      end

      argument :attempted_at, :term do
        allow_nil? false
        public? false
      end

      validate {MustBeProcessing, []}

      change {RecordImportStage, []}
    end

    update :mark_ready do
      description "Publishes a verified master and completes the import."

      argument :master_path, :string do
        allow_nil? false
        public? false
        constraints match: @relative_path_regex, max_length: 1024
      end

      change set_attribute(:master_path, arg(:master_path))
      change set_attribute(:activity, nil)
      change set_attribute(:last_error, nil)
      change set_attribute(:import_finished_at, &DateTime.utc_now/0)
      change transition_state(:ready)
    end

    update :mark_failed do
      description "Records a failed import attempt."

      argument :last_error, :string do
        public? false
        constraints max_length: 4096
      end

      change set_attribute(:last_error, arg(:last_error))
      change set_attribute(:activity, nil)
      change set_attribute(:import_finished_at, &DateTime.utc_now/0)
      change transition_state(:failed)
    end

    update :retry do
      description "Starts a new attempt for a failed import."

      # The transition and its import job commit together.
      transaction? true

      change set_attribute(:last_error, nil)
      change set_attribute(:activity, nil)
      change set_attribute(:import_stage, nil)
      change set_attribute(:import_finished_at, nil)
      change transition_state(:processing)

      # The import job is started inside the retry transaction.
      change {EnqueueImport, []}
    end

    update :clear_upload_source do
      description "Clears the retained source reference of a ready audiobook."

      public? false

      validate {MustBeReady, []}

      change set_attribute(:upload_path, nil)
    end

    update :record_attempt_error do
      description "Records the error of an attempt that will be retried."

      public? false

      argument :last_error, :string do
        allow_nil? false
        public? false
        constraints max_length: 4096
      end

      validate {MustBeProcessing, []}

      change set_attribute(:last_error, arg(:last_error))
      change set_attribute(:activity, nil)
    end

    update :record_cover_result do
      description "Records the private result of cover processing without changing audio state."

      public? false

      argument :cover_path, :string do
        public? false
        constraints match: @relative_path_regex, max_length: 1024
      end

      argument :cover_error, :string do
        public? false
        constraints max_length: 4096
      end

      validate {MustBeProcessing, []}

      change set_attribute(:cover_path, arg(:cover_path))
      change set_attribute(:cover_error, arg(:cover_error))
    end

    update :record_artwork_warning do
      description "Records a warning about the artwork of an import."

      public? false

      argument :cover_error, :string do
        allow_nil? false
        public? false
        constraints max_length: 4096
      end

      validate {MustBeProcessing, []}

      change set_attribute(:cover_error, arg(:cover_error))
    end

    update :record_hls_source do
      description "Records the acquired source of an HLS audiobook."

      public? false

      argument :source_reference, :struct do
        allow_nil? false
        public? false

        constraints instance_of: Source

        description """
        The neutral source reference of the acquired recording, exactly as
        `SoundShelf.HLS.acquire/3` returned it: the
        `SoundShelf.Storage.Source` carrying the `audiobook_id`, the
        `storage_directory` and the relative `source_path` of the acquired
        source. The action stores the source of this audiobook only.
        """
      end

      validate {MustBeProcessing, []}

      change {RecordHlsSource, []}
    end

    action :execution_status, ExecutionStatus do
      description "Reads the transient execution status of an audiobook's import."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose import is read. The status is transient:
        it is read from the audiobook's own state and from the import job the
        queue currently owns.
        """
      end

      run fn input, _context ->
        ExecutionStatus.read(input.arguments.audiobook_id)
      end
    end

    action :import_progress, :map do
      description "Reads the detailed transient progress of an audiobook's import."

      public? false

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose import progress is read. The projection
        is transient and bounded; it never exposes the stored observation, the
        job identity it was matched against, or a raw FFmpeg line. When the one
        executing pass reports a live position, the projection carries that
        pass and position for the book's own detail view only.
        """
      end

      run fn input, _context ->
        ExecutionStatus.progress(input.arguments.audiobook_id)
      end
    end

    action :ready_master, ReadyMaster do
      description "Resolves the owned ready-master reference of an audiobook."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose owned master reference is resolved. It is
        the only ordinary input: no caller chooses a path, a filename or a root.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        ReadyMaster.outcome(input.arguments.audiobook_id, input.arguments[:storage_root])
      end
    end

    action :master_download, MasterDownload do
      description "Resolves the owned ready master of an audiobook."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose owned master is resolved. It is the only
        ordinary input: no caller chooses a path, a filename or a root.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        MasterDownload.resolve(input.arguments.audiobook_id, input.arguments[:storage_root])
      end
    end

    action :probed_master, ProbedMaster do
      description "Resolves the owned ready master of an audiobook and probes it."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose owned master is resolved and probed. It
        is the only ordinary input: no caller chooses a path, a filename or
        a root.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      argument :probe, :function do
        allow_nil? true
        public? false

        description """
        The probe function of this call. It is trusted application code,
        never input: production leaves it unset and the composition uses the
        bounded audio probe.
        """
      end

      run fn input, _context ->
        opts =
          case input.arguments[:probe] do
            probe when is_function(probe, 1) -> [probe: probe]
            _no_probe -> []
          end

        ProbedMaster.resolve(input.arguments.audiobook_id, input.arguments[:storage_root], opts)
      end
    end

    action :save_chapters, SaveChapters do
      description "Starts the write of one audiobook's draft chapter marks into its master."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose chapters are written. It is the only
        ordinary input: no caller chooses a path, a file, a chapter list or
        a job.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        SaveChapters.run(input.arguments.audiobook_id, input.arguments[:storage_root])
      end
    end

    action :restore_original, RestoreOriginal do
      description "Starts the restore of one audiobook's pre-chapters original master."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose original master is restored. It is the
        only ordinary input: no caller chooses a path, a backup, a file or
        a job.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        RestoreOriginal.run(input.arguments.audiobook_id, input.arguments[:storage_root])
      end
    end

    action :restore_original_status, RestoreOriginalStatus do
      description "Reads whether one audiobook's pre-chapters original backup is still available."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose backup availability is read. It is the
        only ordinary input: no caller chooses a path, a backup or a root.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        RestoreOriginalStatus.resolve(
          input.arguments.audiobook_id,
          input.arguments[:storage_root]
        )
      end
    end

    action :cover_read, CoverRead do
      description "Resolves the owned supplied cover of an audiobook."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose owned cover is resolved. It is the only
        ordinary input: no caller chooses a path, a filename or a root.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root of this call. Production leaves it unset and uses the
        configured root.
        """
      end

      run fn input, _context ->
        CoverRead.resolve(input.arguments.audiobook_id, input.arguments[:storage_root])
      end
    end

    action :audiobook_topic, :string do
      description "Names the topic that announces committed changes of one audiobook."

      argument :audiobook_id, :uuid_v7 do
        allow_nil? false

        description """
        The ID of the audiobook whose topic is named. The topic is the
        resource's publication prefix and this ID, joined with the
        publication delimiter.
        """
      end

      run fn input, _context ->
        {:ok,
         Enum.join(
           [Info.prefix(__MODULE__), input.arguments.audiobook_id],
           Info.delimiter(__MODULE__)
         )}
      end
    end

    action :library_topic, :string do
      description "Names the topic that announces a created or updated library record."

      run fn _input, _context ->
        {:ok, Enum.join([Info.prefix(__MODULE__), "library"], Info.delimiter(__MODULE__))}
      end
    end
  end

  # Every update action on a record is announced on the topic of that
  # audiobook. The topic is the one the `audiobook_topic` action names,
  # so a page that shows one audiobook listens to that audiobook
  # only.
  #
  # The announcement is published through the endpoint, so it uses the
  # PubSub the web layer already runs. The payload carries the id of the
  # audiobook and nothing else: a reader never receives a file reference,
  # a path or a diagnostic.
  pub_sub do
    module SoundShelfWeb.Endpoint

    prefix "audiobook"

    publish_all :update, [:_pkey],
      transform: fn notification ->
        case notification.data do
          %{id: audiobook_id} -> %{audiobook_id: audiobook_id}
          _other -> %{audiobook_id: nil}
        end
      end

    publish_all :create, "library",
      transform: fn notification ->
        case notification.data do
          %{id: audiobook_id} -> %{audiobook_id: audiobook_id}
          _other -> %{audiobook_id: nil}
        end
      end

    publish_all :update, "library",
      transform: fn notification ->
        case notification.data do
          %{id: audiobook_id} -> %{audiobook_id: audiobook_id}
          _other -> %{audiobook_id: nil}
        end
      end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :title, :string do
      allow_nil? false
      constraints min_length: 1, max_length: 512
    end

    attribute :author, :string do
      allow_nil? false
      constraints min_length: 1, max_length: 512
    end

    attribute :series, :string do
      constraints max_length: 512
    end

    attribute :source_url, :string do
      constraints max_length: 2048
    end

    attribute :cover_image_url, :string do
      constraints max_length: 2048
    end

    attribute :cover_path, :string do
      constraints match: @relative_path_regex, max_length: 1024
    end

    attribute :acquisition_kind, :atom do
      allow_nil? false
      default :upload
      constraints one_of: [:upload, :hls]
    end

    attribute :playlist_url, :string do
      constraints max_length: 2048
    end

    attribute :upload_path, :string do
      constraints match: @relative_path_regex, max_length: 1024
    end

    attribute :activity, :atom do
      constraints one_of: [:acquiring, :preparing, :verifying]
      public? true
    end

    attribute :import_stage, SoundShelf.Library.Audiobook.ImportStage do
      public? false
    end

    attribute :import_finished_at, :utc_datetime_usec do
      public? false
    end

    attribute :last_error, :string do
      constraints max_length: 4096
    end

    attribute :cover_error, :string do
      constraints max_length: 4096
    end

    attribute :storage_directory, :string do
      allow_nil? false
      constraints match: @relative_path_regex, max_length: 1024
    end

    attribute :master_path, :string do
      constraints match: @relative_path_regex, max_length: 1024
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  calculations do
    calculate :library_execution_status, ExecutionStatus, LibraryExecutionStatus,
      public?: true,
      description: "Reads the transient execution status for a bounded library page."

    calculate :audio_error, :string, AudioError, public?: true

    calculate :cover_warning, :string, CoverWarning, public?: true

    calculate :web_path, :string, fn records, _context ->
      Enum.map(records, &"/audiobooks/#{&1.id}")
    end do
      public? true
    end
  end

  identities do
    identity :unique_storage_directory, [:storage_directory]
    identity :unique_master_path, [:master_path]
  end
end
