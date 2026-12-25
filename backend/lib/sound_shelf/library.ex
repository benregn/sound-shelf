defmodule SoundShelf.Library do
  @moduledoc """
  The audiobook library.

  This domain owns the audiobook rules. Clients accept approved uploads and
  approved HLS imports, read the library, read the transient execution status
  of an import, resolve the owned ready master and the owned supplied cover
  of an audiobook, name the
  announcement topics, record activity and retry failed imports through the
  functions generated here.
  Internal processing uses the same actions, with private arguments that only
  trusted callers can supply.
  """

  use Ash.Domain, extensions: [AshJsonApi.Domain]

  json_api do
    routes do
      base_route "/audiobooks", SoundShelf.Library.Audiobook do
        get(:read)
        post(:accept_hls_submission)
        patch(:retry, route: "/:id/retry")
      end
    end
  end

  resources do
    resource SoundShelf.Library.Audiobook do
      define :accept_upload, action: :accept_upload
      define :accept_hls, action: :accept_hls
      define :cleanup_rejected_upload, action: :cleanup_rejected_upload
      define :cleanup_rejected_hls, action: :cleanup_rejected_hls
      define :get_audiobook, action: :read, get_by: [:id]
      define :list_audiobooks, action: :list
      define :execution_status, action: :execution_status, args: [:audiobook_id]
      define :import_progress, action: :import_progress, args: [:audiobook_id]
      define :master_download, action: :master_download, args: [:audiobook_id]
      define :ready_master, action: :ready_master, args: [:audiobook_id]
      define :probed_master, action: :probed_master, args: [:audiobook_id]
      define :save_chapters, action: :save_chapters, args: [:audiobook_id]
      define :restore_original, action: :restore_original, args: [:audiobook_id]
      define :restore_original_status, action: :restore_original_status, args: [:audiobook_id]
      define :cover_read, action: :cover_read, args: [:audiobook_id]
      define :record_activity, action: :record_activity
      define :mark_ready, action: :mark_ready
      define :mark_failed, action: :mark_failed
      define :retry, action: :retry
      define :clear_upload_source, action: :clear_upload_source
      define :record_attempt_error, action: :record_attempt_error
      define :record_import_stage, action: :record_import_stage
      define :record_artwork_warning, action: :record_artwork_warning
      define :record_cover_result, action: :record_cover_result
      define :record_hls_source, action: :record_hls_source
      define :audiobook_topic, action: :audiobook_topic, args: [:audiobook_id]
      define :library_topic, action: :library_topic
    end

    resource SoundShelf.Library.ChapterMark do
      define :mark_chapter, action: :mark, args: [:audiobook_id]
      define :unmark_chapter, action: :unmark
      define :list_chapter_marks, action: :list_for_book, args: [:audiobook_id]
    end

    resource SoundShelf.Library.ChapterWrite do
      define :chapter_write_plan, action: :write_plan, args: [:positions_ms, :codec]
      define :chapter_write_state, action: :state, args: [:audiobook_id]
      define :lock_chapter_write, action: :lock, args: [:audiobook_id]
      define :chapter_backup_sweep_topic, action: :backup_sweep_topic
    end
  end
end
