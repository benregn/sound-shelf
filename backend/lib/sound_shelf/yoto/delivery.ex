defmodule SoundShelf.Yoto.Delivery do
  @moduledoc """
  The one durable delivery identity of an audiobook.

  A delivery starts as `pending`. Retrying is permitted only from `failed`,
  and claiming playlist creation is permitted only from `pending`. The
  database permits one row for an audiobook, so a repeated acceptance can
  never create a second delivery identity.

  The resource stores only durable delivery state: no connection reference,
  credential, checksum, path, upload ID, job ledger or provider response.
  """

  use Ash.Resource,
    domain: SoundShelf.Yoto,
    data_layer: AshPostgres.DataLayer,
    extensions: [AshStateMachine]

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
                         'create_rejected', 'master_unavailable', 'reconnect_required',
                         'connection_unavailable', 'upload_failed', 'transcode_failed',
                         'transcode_timeout', 'invalid_playlist'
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
    end
  end

  state_machine do
    state_attribute(:status)
    initial_states([:pending])
    default_initial_state(:pending)

    # Delivered, failed and unknown are valid persisted outcomes. This ticket
    # has no worker actions that move a row into those states yet.
    extra_states([:delivered, :unknown])

    transitions do
      transition(:retry_delivery, from: [:failed], to: [:pending])
      transition(:claim_delivery_creation, from: [:pending], to: [:creating])
      transition(:fail_pending_delivery, from: [:pending], to: [:failed])
      transition(:complete_delivery, from: [:creating], to: [:delivered])
      transition(:mark_delivery_unknown, from: [:creating], to: [:unknown])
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
                      :reconnect_required,
                      :connection_unavailable,
                      :upload_failed,
                      :transcode_failed,
                      :transcode_timeout,
                      :invalid_playlist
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

  attributes do
    uuid_v7_primary_key :id

    attribute :failure_code, :atom do
      constraints one_of: [
                    :create_rejected,
                    :master_unavailable,
                    :reconnect_required,
                    :connection_unavailable,
                    :upload_failed,
                    :transcode_failed,
                    :transcode_timeout,
                    :invalid_playlist
                  ]
    end

    attribute :playlist_id, :string do
      constraints max_length: 128
    end

    attribute :playlist_title, :string do
      constraints max_length: 140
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
