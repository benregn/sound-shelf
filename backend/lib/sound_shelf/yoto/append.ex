defmodule SoundShelf.Yoto.Append do
  @moduledoc """
  One durable append operation for a (book, playlist) pair.

  An append starts as `pending`. The worker claims it into `appending`
  before the single write, then settles it as `appended`, `refused`,
  `failed` or `unconfirmed`. Two partial unique indexes enforce the
  invariants in storage: one unsettled operation per pair, and one
  unresolved write per target playlist.

  The resource stores only durable append state: the frozen destination
  and owner identity, the claim evidence for read-only verification, and
  the status. The provider owner identity is the reconnect guard; the
  singleton connection row is upserted in place, so its ID can never
  evidence a retargeting. No payload, credential, path, provider response
  or signed URL is ever persisted.
  """

  use Ash.Resource,
    domain: SoundShelf.Yoto,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine],
    notifiers: [Ash.Notifier.PubSub]

  alias Ash.Notifier.PubSub.Info

  postgres do
    repo SoundShelf.Repo
    table "yoto_appends"

    references do
      reference :audiobook
    end

    check_constraints do
      check_constraint :status,
                       "yoto_appends_status_known",
                       check: "status IN ('pending', 'appending', 'appended', 'refused', 'failed', 'unconfirmed')",
                       message: "must be a known append status"

      check_constraint :failure_code,
                       "yoto_appends_failure_code_safe",
                       check: """
                       failure_code IS NULL OR failure_code IN (
                         'master_unavailable', 'too_large', 'too_long', 'not_ready',
                         'unknown_duration', 'invalid_media', 'not_found',
                         'reconnect_required', 'not_connected', 'connection_unavailable',
                         'upload_failed', 'transcode_failed', 'transcode_timeout',
                         'target_missing', 'target_foreign', 'target_deleted',
                         'target_owner_changed', 'target_shape', 'target_unmeasurable',
                         'target_unsupported', 'target_full', 'no_chapter_marks',
                         'chapter_conflict', 'marked_chapters_do_not_fit', 'chapter_audio_failed'
                       )
                       """,
                       message: "must be a safe failure code"

      check_constraint :playlist_id,
                       "yoto_appends_playlist_id_shape",
                       check: "playlist_id ~ '^[A-Za-z0-9]{5}$'",
                       message: "must be a five-character alphanumeric playlist ID"

      check_constraint :playlist_title,
                       "yoto_appends_playlist_title_bounded",
                       check: "length(playlist_title) BETWEEN 1 AND 140",
                       message: "must be between 1 and 140 characters"

      check_constraint :marked_positions_ms,
                       "yoto_appends_marked_positions_valid",
                       check: """
                       marked_positions_ms IS NULL OR (
                         cardinality(marked_positions_ms) BETWEEN 1 AND 100 AND
                         0 <= ALL(marked_positions_ms)
                       )
                       """,
                       message: "must be one to one hundred nonnegative positions"

      check_constraint :claim_suffix_count,
                       "yoto_appends_claim_suffix_count_bounded",
                       check: "claim_suffix_count IS NULL OR claim_suffix_count BETWEEN 1 AND 100",
                       message: "must be between 1 and 100"

      check_constraint :claim_suffix_digest,
                       "yoto_appends_claim_suffix_digest_shape",
                       check: "claim_suffix_digest IS NULL OR claim_suffix_digest ~ '^[a-f0-9]{64}$'",
                       message: "must be a lowercase SHA256 hex digest"
    end
  end

  state_machine do
    state_attribute(:status)
    initial_states([:pending])
    default_initial_state(:pending)

    extra_states([:appended, :refused, :unconfirmed])

    transitions do
      transition(:claim_append_write, from: [:pending], to: [:appending])
      transition(:fail_append, from: [:pending, :appending], to: [:failed])
      transition(:refuse_append, from: [:pending, :appending], to: [:refused])
      transition(:complete_append, from: [:appending], to: [:appended])
      transition(:mark_append_unconfirmed, from: [:appending], to: [:unconfirmed])
      transition(:confirm_append_applied, from: [:unconfirmed], to: [:appended])
      transition(:confirm_append_not_applied, from: [:unconfirmed], to: [:failed, :appended])
    end
  end

  actions do
    defaults [:read]

    read :for_audiobook do
      description "Lists the appends of one audiobook, most recent first."

      argument :audiobook_id, :uuid_v7 do
        allow_nil? false
      end

      filter expr(audiobook_id == ^arg(:audiobook_id))

      prepare build(sort: [inserted_at: :desc])
    end

    create :accept_append do
      description "Accepts one eligible audiobook for appending to an owned playlist."

      transaction? true
      accept []

      argument :audiobook_id, :string do
        allow_nil? true

        description """
        The ID of the audiobook to append. It is the only ordinary input
        alongside the destination: no caller chooses a path, a filename,
        a root or a write payload.
        """
      end

      argument :playlist_id, :string do
        allow_nil? false
        constraints trim?: false, match: ~r/\A[A-Za-z0-9]{5}\z/

        description """
        The five-character provider playlist ID of the destination. The
        server validates ownership and shape; the caller never supplies
        playlist content.
        """
      end

      argument :segmentation, :atom do
        allow_nil? true
        constraints one_of: [:whole_book, :marked_chapters]

        description """
        The explicit upload segmentation. Missing and `:whole_book` are the
        unchanged one-track append; `:marked_chapters` snapshots the
        server-read chapter marks at acceptance.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false
      end

      argument :probe, :function do
        allow_nil? true
        public? false
        constraints arity: 1
      end

      argument :stat, :function do
        allow_nil? true
        public? false
        constraints arity: 1
      end

      change {SoundShelf.Yoto.Append.Changes.ValidateAcceptance, []}
      change {SoundShelf.Yoto.Append.Changes.EnqueueAppend, []}
    end

    update :claim_append_write do
      description """
      Claims the right to write one pending append. The bare transition is
      the serialization point of the read-modify-write: the durable
      single-target-write index admits at most one holder per playlist, so
      everything target-dependent after it is race-free with respect to
      other SoundShelf writes.
      """

      transaction? true

      change transition_state(:appending)
    end

    update :record_append_evidence do
      description """
      Records the verification evidence of one claimed append. The evidence
      is only knowable after the final reads inside the hold, so it commits
      after the claim — always before the one write it describes.
      """

      transaction? true

      argument :claim_chapter_key, :string do
        allow_nil? true
      end

      argument :claim_track_reference, :string do
        allow_nil? true
      end

      argument :claim_digest, :string do
        allow_nil? false
      end

      argument :claim_suffix_count, :integer do
        allow_nil? true
        constraints min: 1, max: 100
      end

      argument :claim_suffix_digest, :string do
        allow_nil? true
        constraints trim?: false, min_length: 64, max_length: 64, match: ~r/\A[a-f0-9]{64}\z/
      end

      validate attribute_equals(:status, :appending)
      validate {SoundShelf.Yoto.Append.Validations.EvidenceShape, []}

      change set_attribute(:claim_chapter_key, arg(:claim_chapter_key))
      change set_attribute(:claim_track_reference, arg(:claim_track_reference))
      change set_attribute(:claim_digest, arg(:claim_digest))
      change set_attribute(:claim_suffix_count, arg(:claim_suffix_count))
      change set_attribute(:claim_suffix_digest, arg(:claim_suffix_digest))
    end

    update :fail_append do
      description """
      Marks an append failed before any playlist write. The one write is
      the point of no return: before it, every failure is provably
      write-free and settles failed — never unconfirmed.
      """

      transaction? true

      argument :failure_code, :atom do
        allow_nil? false

        constraints one_of: [
                      :master_unavailable,
                      :too_large,
                      :too_long,
                      :not_ready,
                      :unknown_duration,
                      :invalid_media,
                      :not_found,
                      :reconnect_required,
                      :not_connected,
                      :connection_unavailable,
                      :upload_failed,
                      :transcode_failed,
                      :transcode_timeout,
                      :no_chapter_marks,
                      :chapter_conflict,
                      :marked_chapters_do_not_fit,
                      :chapter_audio_failed
                    ]
      end

      change set_attribute(:failure_code, arg(:failure_code))
      change transition_state(:failed)
    end

    update :refuse_append do
      description "Marks an append refused: the target cannot be written."

      transaction? true

      argument :failure_code, :atom do
        allow_nil? false

        constraints one_of: [
                      :target_missing,
                      :target_foreign,
                      :target_deleted,
                      :target_owner_changed,
                      :target_shape,
                      :target_unmeasurable,
                      :target_unsupported,
                      :target_full,
                      :invalid_media
                    ]
      end

      change set_attribute(:failure_code, arg(:failure_code))
      change transition_state(:refused)
    end

    update :complete_append do
      description "Marks a claimed append successfully written and verified."

      transaction? true

      change transition_state(:appended)
    end

    update :mark_append_unconfirmed do
      description "Marks a claimed append unconfirmed: the write outcome is unknown."

      transaction? true

      change transition_state(:unconfirmed)
    end

    update :confirm_append_applied do
      description """
      Operator recovery: resolves the write as applied after a read-only
      canonical detail read proves the exact claimed outcome. Never enqueues
      a job and never writes to the provider.
      """

      transaction? true
      require_atomic? false
      accept []

      change {SoundShelf.Yoto.Append.Changes.VerifyRecovery, expected: :applied}
    end

    update :confirm_append_not_applied do
      description """
      Operator recovery: resolves the write as failed only after two
      read-only canonical detail reads, 60 seconds apart, both prove the
      exact pre-write state. If either read proves the exact addition, the
      append resolves as applied instead. The settle window bounds but does
      not eliminate a delayed-application race. Never enqueues a job and
      never writes to the provider.
      """

      transaction? true
      require_atomic? false
      accept []

      argument :confirm_not_applied, :boolean do
        allow_nil? false

        description """
        The operator's explicit confirmation that the playlist shows no
        trace of the intended addition. Missing or false is refused.
        """
      end

      validate argument_equals(:confirm_not_applied, true)

      change {SoundShelf.Yoto.Append.Changes.VerifyRecovery, expected: :not_applied}
    end

    action :append_topic, :string do
      description "Names the topic that announces committed changes of one append."

      argument :audiobook_id, :uuid_v7 do
        allow_nil? false
      end

      run fn input, _context ->
        {:ok,
         Enum.join(
           [Info.prefix(__MODULE__), "append", input.arguments.audiobook_id],
           Info.delimiter(__MODULE__)
         )}
      end
    end
  end

  pub_sub do
    module SoundShelf.PubSubBroadcast
    name SoundShelf.PubSub
    prefix "yoto"

    transform fn notification ->
      case notification.data do
        %{audiobook_id: audiobook_id} -> {:yoto_append_changed, audiobook_id}
        _other -> {:yoto_append_changed, nil}
      end
    end

    publish :accept_append, ["append", :audiobook_id]
    publish :claim_append_write, ["append", :audiobook_id]
    publish :fail_append, ["append", :audiobook_id]
    publish :refuse_append, ["append", :audiobook_id]
    publish :complete_append, ["append", :audiobook_id]
    publish :mark_append_unconfirmed, ["append", :audiobook_id]
    publish :confirm_append_applied, ["append", :audiobook_id]
    publish :confirm_append_not_applied, ["append", :audiobook_id]
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :failure_code, :atom do
      constraints one_of: [
                    :master_unavailable,
                    :too_large,
                    :too_long,
                    :not_ready,
                    :unknown_duration,
                    :invalid_media,
                    :not_found,
                    :reconnect_required,
                    :not_connected,
                    :connection_unavailable,
                    :upload_failed,
                    :transcode_failed,
                    :transcode_timeout,
                    :no_chapter_marks,
                    :chapter_conflict,
                    :marked_chapters_do_not_fit,
                    :chapter_audio_failed,
                    :target_missing,
                    :target_foreign,
                    :target_deleted,
                    :target_owner_changed,
                    :target_shape,
                    :target_unmeasurable,
                    :target_unsupported,
                    :target_full
                  ]
    end

    attribute :playlist_id, :string do
      allow_nil? false
      constraints match: ~r/\A[A-Za-z0-9]{5}\z/
    end

    attribute :playlist_title, :string do
      allow_nil? false
      constraints min_length: 1, max_length: 140, match: ~r/\S/
    end

    attribute :owner_user_id, :string do
      allow_nil? false
    end

    attribute :claim_chapter_key, :string
    attribute :claim_track_reference, :string
    attribute :claim_digest, :string

    attribute :claim_suffix_count, :integer do
      constraints min: 1, max: 100
    end

    attribute :claim_suffix_digest, :string do
      constraints min_length: 64, max_length: 64, match: ~r/\A[a-f0-9]{64}\z/
    end

    attribute :marked_positions_ms, {:array, :integer} do
      constraints items: [min: 0], min_length: 1, max_length: 100
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  relationships do
    belongs_to :audiobook, SoundShelf.Library.Audiobook do
      allow_nil? false
    end
  end
end
