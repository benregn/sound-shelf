defmodule SoundShelf.Library do
  @moduledoc """
  The audiobook library.

  This domain owns the audiobook rules. Clients accept approved uploads and
  approved HLS imports, read the library, read the transient execution status
  of an import, resolve the owned ready master of an audiobook, name the
  announcement topics, record activity and retry failed imports through the
  functions generated here.
  Internal processing uses the same actions, with private arguments that only
  trusted callers can supply.
  """

  use Ash.Domain

  alias SoundShelf.Library.Audiobook.Changes.AcceptHlsImport
  alias SoundShelf.Library.Audiobook.Changes.AcceptStagedUpload

  resources do
    resource SoundShelf.Library.Audiobook do
      define :accept_upload, action: :accept_upload
      define :accept_hls, action: :accept_hls
      define :get_audiobook, action: :read, get_by: [:id]
      define :list_audiobooks, action: :list
      define :execution_status, action: :execution_status, args: [:audiobook_id]
      define :master_download, action: :master_download, args: [:audiobook_id]
      define :record_activity, action: :record_activity
      define :mark_ready, action: :mark_ready
      define :mark_failed, action: :mark_failed
      define :retry, action: :retry
      define :clear_upload_source, action: :clear_upload_source
      define :record_attempt_error, action: :record_attempt_error
      define :record_artwork_warning, action: :record_artwork_warning
      define :record_cover_result, action: :record_cover_result
      define :record_hls_source, action: :record_hls_source
      define :audiobook_topic, action: :audiobook_topic, args: [:audiobook_id]
      define :library_topic, action: :library_topic
    end
  end

  @doc """
  Removes the staged source of a rejected upload.

  This is the trusted caller's cleanup path for a rejection that Ash found
  before the acceptance transaction, so the action's own cleanup never ran.
  It is the same cleanup as `AcceptStagedUpload.cleanup_rejected_source/2`.
  """
  @spec cleanup_rejected_upload(map(), keyword()) :: :ok | {:error, atom()}
  def cleanup_rejected_upload(reference, opts \\ []) do
    AcceptStagedUpload.cleanup_rejected_source(reference, opts)
  end

  @doc """
  Removes the empty reservation of a rejected HLS import.

  This is the trusted caller's cleanup path for a rejection that Ash found
  before the acceptance transaction, so the action's own cleanup never ran.
  It is the same cleanup as `AcceptHlsImport.cleanup_rejected_reservation/2`.
  """
  @spec cleanup_rejected_hls(map(), keyword()) :: :ok | {:error, atom()}
  def cleanup_rejected_hls(reservation, opts \\ []) do
    AcceptHlsImport.cleanup_rejected_reservation(reservation, opts)
  end
end
