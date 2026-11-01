defmodule SoundShelf.Library do
  @moduledoc """
  The audiobook library.

  This domain owns the audiobook rules. Clients accept approved uploads and
  approved HLS imports, read the library, read the transient execution status
  of an import, resolve the owned ready master of an audiobook, record
  activity and retry failed imports through the functions generated here.
  Internal processing uses the same actions, with private arguments that only
  trusted callers can supply.
  """

  use Ash.Domain

  @doc """
  The topic the live pages of one audiobook listen to.

  The library announces every update of a record on the topic of that
  record. A page that shows one audiobook listens to that topic only, so
  it never hears the changes of another audiobook.

  The topic is built here and in the publication of the audiobook
  resource, and both name it the same way. The end-to-end test of the
  detail page proves that they do.
  """
  @library_topic "audiobook:library"

  @spec audiobook_topic(String.t()) :: String.t()
  def audiobook_topic(audiobook_id) when is_binary(audiobook_id) do
    "audiobook:" <> audiobook_id
  end

  @doc "The topic that announces that a library record was created or updated."
  @spec library_topic() :: String.t()
  def library_topic, do: @library_topic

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
    end
  end
end
