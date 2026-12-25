defmodule SoundShelf.Yoto.Delivery do
  @moduledoc """
  The one durable delivery identity of an audiobook.

  A delivery starts as `pending`. Retrying is permitted only from `failed`,
  claiming playlist creation is permitted only from `pending`, and the
  worker-owned terminal outcomes are `delivered`, `failed` and `unknown`.
  The database permits one row for an audiobook, so a repeated acceptance
  can never create a second delivery identity.

  The resource stores only durable delivery state: no connection reference,
  credential, checksum, path, upload ID, job ledger or provider response.
  """

  use Ash.Resource,
    domain: SoundShelf.Yoto,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine],
    notifiers: [Ash.Notifier.PubSub]

  alias Ash.Notifier.PubSub.Info

  postgres do
    repo SoundShelf.Repo
    table "yoto_deliveries"

    references do
      reference :audiobook
    end

    check_constraints do
      check_constraint :status,
                       "yoto_deliveries_status_known",
                       check: "status IN ('pending', 'creating', 'delivered', 'failed', 'unknown')",
                       message: "must be a known delivery status"

      check_constraint :failure_code,
                       "yoto_deliveries_failure_code_safe",
                       check: """
                       failure_code IS NULL OR failure_code IN (
                         'master_unavailable', 'too_large', 'invalid_media', 'unknown_duration',
                         'too_long', 'reconnect_required', 'connection_unavailable', 'upload_failed',
                         'transcode_failed', 'transcode_timeout', 'invalid_playlist',
                         'no_chapter_marks', 'chapter_conflict', 'marked_chapters_do_not_fit',
                         'chapter_audio_failed'
                       )
                       """,
                       message: "must be a safe failure code"

      check_constraint :playlist_id,
                       "yoto_deliveries_playlist_id_bounded",
                       check: "playlist_id IS NULL OR length(playlist_id) <= 128",
                       message: "must be at most 128 characters"

      check_constraint :playlist_title,
                       "yoto_deliveries_playlist_title_bounded",
                       check: "playlist_title IS NULL OR length(playlist_title) <= 140",
                       message: "must be at most 140 characters"

      check_constraint :marked_positions_ms,
                       "yoto_deliveries_marked_positions_valid",
                       check: """
                       marked_positions_ms IS NULL OR (
                         cardinality(marked_positions_ms) BETWEEN 1 AND 100 AND
                         0 <= ALL(marked_positions_ms)
                       )
                       """,
                       message: "must be one to one hundred nonnegative positions"
    end
  end

  state_machine do
    state_attribute(:status)
    initial_states([:pending])
    default_initial_state(:pending)

    extra_states([:delivered, :unknown])

    transitions do
      transition(:retry_delivery, from: [:failed], to: [:pending])
      transition(:claim_delivery_creation, from: [:pending], to: [:creating])
      transition(:fail_pending_delivery, from: [:pending], to: [:failed])
      transition(:complete_delivery, from: [:creating], to: [:delivered])
      transition(:mark_delivery_unknown, from: [:creating], to: [:unknown])
      transition(:attach_confirmed_playlist, from: [:creating, :unknown], to: [:delivered])
      transition(:retry_after_confirmed_absence, from: [:creating, :unknown], to: [:pending])
    end
  end

  actions do
    defaults [:read]

    create :accept_delivery do
      description "Accepts one eligible audiobook for delivery to Yoto."

      transaction? true
      accept []

      argument :audiobook_id, :string do
        # The action itself normalizes a missing ID to the fixed not-found
        # refusal, so Ash's generic required-argument error must not win first.
        allow_nil? true

        description """
        The ID of the audiobook to deliver. It is the only ordinary input:
        no caller chooses a path, a filename or a root.
        """
      end

      argument :segmentation, :atom do
        allow_nil? true
        constraints one_of: [:whole_book, :marked_chapters]

        description """
        The explicit upload segmentation. Missing and `:whole_book` are the
        unchanged one-track whole-book delivery; `:marked_chapters` snapshots
        the server-read chapter marks at acceptance.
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

      change {SoundShelf.Yoto.Delivery.Changes.ValidateMaster, []}
      change {SoundShelf.Yoto.Delivery.Changes.EnqueueDelivery, []}
    end

    update :retry_delivery do
      description "Retries a failed delivery with the same durable identity."

      transaction? true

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

      change {SoundShelf.Yoto.Delivery.Changes.ValidateMaster, []}
      change set_attribute(:failure_code, nil)
      change transition_state(:pending)
      change {SoundShelf.Yoto.Delivery.Changes.EnqueueDelivery, []}
    end

    update :claim_delivery_creation do
      description "Claims the right to create the remote playlist of a pending delivery."

      transaction? true

      change transition_state(:creating)
    end

    update :fail_pending_delivery do
      description "Marks a pending delivery failed before remote playlist creation."

      transaction? true

      argument :failure_code, :atom do
        allow_nil? false

        constraints one_of: [
                      :master_unavailable,
                      :too_large,
                      :invalid_media,
                      :unknown_duration,
                      :too_long,
                      :reconnect_required,
                      :connection_unavailable,
                      :upload_failed,
                      :transcode_failed,
                      :transcode_timeout,
                      :invalid_playlist,
                      :no_chapter_marks,
                      :chapter_conflict,
                      :marked_chapters_do_not_fit,
                      :chapter_audio_failed
                    ]
      end

      change set_attribute(:failure_code, arg(:failure_code))
      change transition_state(:failed)
    end

    update :complete_delivery do
      description "Marks a claimed delivery delivered with its returned playlist association."

      transaction? true

      argument :playlist_id, :string do
        allow_nil? false
        constraints trim?: false, match: ~r/\A[A-Za-z0-9]{5}\z/
      end

      argument :playlist_title, :string do
        allow_nil? false
        constraints trim?: false, min_length: 1, max_length: 140, match: ~r/\S/
      end

      change set_attribute(:playlist_id, arg(:playlist_id))
      change set_attribute(:playlist_title, arg(:playlist_title))
      change transition_state(:delivered)
    end

    update :mark_delivery_unknown do
      description "Marks a claimed delivery unknown without clearing the create guard."

      transaction? true

      change transition_state(:unknown)
    end

    action :delivery_topic, :string do
      description "Names the topic that announces committed changes of one delivery."

      argument :audiobook_id, :uuid_v7 do
        allow_nil? false

        description """
        The ID of the audiobook whose delivery topic is named. The topic is
        the resource's publication prefix, the delivery segment and this ID,
        joined with the publication delimiter.
        """
      end

      run fn input, _context ->
        {:ok,
         Enum.join(
           [Info.prefix(__MODULE__), "delivery", input.arguments.audiobook_id],
           Info.delimiter(__MODULE__)
         )}
      end
    end

    update :attach_confirmed_playlist do
      description """
      Operator recovery: attaches the confirmed playlist association of an
      uncertain delivery whose create reached Yoto. Never enqueues a job,
      never calls the provider, and refuses active jobs and existing
      associations inside the write transaction.
      """

      transaction? true
      accept []

      argument :playlist_id, :string do
        allow_nil? false
        constraints trim?: false, match: ~r/\A[A-Za-z0-9]{5}\z/
      end

      argument :playlist_title, :string do
        allow_nil? false
        constraints trim?: false, min_length: 1, max_length: 140, match: ~r/\S/
      end

      validate {SoundShelf.Yoto.Delivery.Validations.RecoveryGuard, []}

      change set_attribute(:playlist_id, arg(:playlist_id))
      change set_attribute(:playlist_title, arg(:playlist_title))
      change set_attribute(:failure_code, nil)
      change transition_state(:delivered)
    end

    update :retry_after_confirmed_absence do
      description """
      Operator recovery: retries an uncertain delivery after the operator
      confirmed that no playlist was created. Runs the same validation and
      transactional enqueue as an ordinary retry, and refuses active jobs
      and existing associations inside the write transaction.
      """

      transaction? true
      accept []

      argument :confirm_no_playlist, :boolean do
        allow_nil? false

        description """
        The operator's explicit confirmation that the Yoto app shows no
        playlist for this delivery. Missing or false is refused: an
        uncertain outcome is never retried on a guess.
        """
      end

      validate argument_equals(:confirm_no_playlist, true)
      validate {SoundShelf.Yoto.Delivery.Validations.RecoveryGuard, []}

      change {SoundShelf.Yoto.Delivery.Changes.ValidateMaster, []}
      change set_attribute(:failure_code, nil)
      change transition_state(:pending)
      change {SoundShelf.Yoto.Delivery.Changes.EnqueueDelivery, []}
    end

    action :delivery_controls, SoundShelf.Yoto.Delivery.Actions.DeliveryControls do
      description "Reads the delivery controls projection of one audiobook's page."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose delivery controls are read. The
        projection is transient: it is read from the delivery row and from
        the job the queue currently owns.
        """
      end

      run fn input, _context ->
        SoundShelf.Yoto.Delivery.Actions.DeliveryControls.read(input.arguments.audiobook_id)
      end
    end

    action :delivery_eligibility, :atom do
      description "Checks the delivery eligibility of one audiobook without writing anything."

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose owned master eligibility is checked.
        It is the only input: no caller chooses a path, a filename or a root.
        """
      end

      run fn input, _context ->
        case SoundShelf.Yoto.Delivery.Changes.ValidateMaster.check_master(
               input.arguments.audiobook_id,
               []
             ) do
          :ok -> {:ok, :eligible}
          {:error, code} -> {:ok, code}
        end
      end
    end
  end

  # Acceptance, retry, operator recovery and worker-owned terminal writes
  # are announced after their commits. The payload carries only the
  # audiobook ID; readers reread durable state before rendering it. The
  # broadcast boundary is non-raising, so notification failure cannot turn a
  # committed write into a caller failure.
  pub_sub do
    module SoundShelf.PubSubBroadcast
    name SoundShelf.PubSub
    prefix "yoto"

    transform fn notification ->
      case notification.data do
        %{audiobook_id: audiobook_id} -> {:yoto_delivery_changed, audiobook_id}
        _other -> {:yoto_delivery_changed, nil}
      end
    end

    publish :accept_delivery, ["delivery", :audiobook_id]
    publish :retry_delivery, ["delivery", :audiobook_id]
    publish :fail_pending_delivery, ["delivery", :audiobook_id]
    publish :complete_delivery, ["delivery", :audiobook_id]
    publish :mark_delivery_unknown, ["delivery", :audiobook_id]
    publish :attach_confirmed_playlist, ["delivery", :audiobook_id]
    publish :retry_after_confirmed_absence, ["delivery", :audiobook_id]
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :failure_code, :atom do
      constraints one_of: [
                    :master_unavailable,
                    :too_large,
                    :invalid_media,
                    :unknown_duration,
                    :too_long,
                    :reconnect_required,
                    :connection_unavailable,
                    :upload_failed,
                    :transcode_failed,
                    :transcode_timeout,
                    :invalid_playlist,
                    :no_chapter_marks,
                    :chapter_conflict,
                    :marked_chapters_do_not_fit,
                    :chapter_audio_failed
                  ]
    end

    attribute :playlist_id, :string do
      constraints max_length: 128
    end

    attribute :playlist_title, :string do
      constraints max_length: 140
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

  identities do
    identity :unique_audiobook, [:audiobook_id]
  end
end
