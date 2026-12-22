defmodule SoundShelf.Yoto do
  @moduledoc """
  Ash domain interface for the installation's Yoto connection.

  Exposes guarded credential replacement, reconnection marking, metadata-only
  status reads, delivery and append actions, and the trusted current-row reads
  through the resources' actions. Delivery and append announcements use the
  resources' Ash notifiers.
  """

  use Ash.Domain

  resources do
    resource SoundShelf.Yoto.Connection do
      define :save_connection, action: :save_connection
      define :require_reconnection, action: :require_reconnection
      define :connection_status, action: :connection_status, not_found_error?: false
      define :current_connection, action: :read, get?: true, not_found_error?: false
    end

    resource SoundShelf.Yoto.Append do
      define :accept_append, action: :accept_append, args: [:audiobook_id, :playlist_id]
      define :claim_append_write, action: :claim_append_write
      define :record_append_evidence, action: :record_append_evidence
      define :fail_append, action: :fail_append, args: [:failure_code]
      define :refuse_append, action: :refuse_append, args: [:failure_code]
      define :complete_append, action: :complete_append
      define :mark_append_unconfirmed, action: :mark_append_unconfirmed
      define :confirm_append_applied, action: :confirm_append_applied
      define :confirm_append_not_applied, action: :confirm_append_not_applied
      define :get_append, action: :read, get_by: [:id]

      define :appends_for_audiobook,
        action: :for_audiobook,
        args: [:audiobook_id]

      define :append_topic, action: :append_topic, args: [:audiobook_id]
    end

    resource SoundShelf.Yoto.Delivery do
      define :accept_delivery, action: :accept_delivery, args: [:audiobook_id]
      define :retry_delivery, action: :retry_delivery
      define :claim_delivery_creation, action: :claim_delivery_creation
      define :fail_pending_delivery, action: :fail_pending_delivery, args: [:failure_code]
      define :complete_delivery, action: :complete_delivery, args: [:playlist_id, :playlist_title]
      define :mark_delivery_unknown, action: :mark_delivery_unknown
      define :get_delivery, action: :read, get_by: [:id]

      define :delivery_for_audiobook,
        action: :read,
        get_by: [:audiobook_id],
        not_found_error?: false

      define :delivery_eligibility, action: :delivery_eligibility, args: [:audiobook_id]
      define :delivery_topic, action: :delivery_topic, args: [:audiobook_id]
      define :delivery_controls, action: :delivery_controls, args: [:audiobook_id]
    end
  end
end
