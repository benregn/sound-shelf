defmodule SoundShelf.Library.ChapterMark do
  @moduledoc """
  One draft chapter start marked by ear on one audiobook.

  A chapter mark is a position in milliseconds on the audiobook's owned ready
  master. Marks are drafts: they are stored one by one as the listener marks
  or unmarks them, they survive a reload and a restart, and nothing is ever
  written to the audio file by this resource. The sequential `Chapter 1`,
  `Chapter 2`, … labels are derived from the sorted playback order when the
  marks are read; no number is stored.

  Each mark is its own row, so two browser tabs marking different starts
  never overwrite each other: `mark` adds one validated position and
  `unmark` removes exactly one row. `mark` is idempotent on the book and
  position pair: re-marking a position the book already has returns the
  existing row instead of failing or duplicating it.

  A position can be marked only on an eligible book:

  - the audiobook must exist and be ready, because the position is checked
    against the master and a book without a usable master has no playback
    duration;
  - the master must not carry embedded chapters already, because the chapter
    helper exists for chapterless books — a master that has chapters is
    already finished for this helper's purpose, and it is also what a
    successful write will look like, so this check is what keeps a saved
    book uneditable in this release;
  - the position must not be negative and must be inside the master's
    probed duration, so a start at the very end of the audio or beyond it
    is refused. The beginning of the book is a valid start.

  The probed duration and the embedded chapters are read from the master
  itself when the write is validated, never from browser input. The
  validation resolves the master through the library's own owned-master
  resolution and probes it through the audio substrate, outside the short
  database transaction. A book the queue is still saving is refused before
  anything is probed: the write in flight belongs to the marks it was
  started from, so the draft stays frozen until the job finishes or fails.
  The embedded-chapters check after it covers the terminal saved state,
  because chapters written to the file are embedded chapters.

  The resource stores no path, no probe result and no derived ordering. It
  never touches the filesystem itself: the master resolution and the probe
  belong to the library action and the audio substrate, and their results
  reach this resource only inside the validation of the write.
  """

  use Ash.Resource,
    domain: SoundShelf.Library,
    data_layer: AshPostgres.DataLayer

  alias SoundShelf.Library.ChapterMark.Changes.ValidateMarkablePosition
  alias SoundShelf.Library.ChapterMark.Changes.ValidateUnmarkableBook

  postgres do
    repo SoundShelf.Repo
    table "chapter_marks"

    references do
      reference :audiobook
    end

    check_constraints do
      check_constraint :position_ms,
                       "chapter_marks_position_ms_not_negative",
                       check: "position_ms >= 0",
                       message: "must not be negative"
    end
  end

  actions do
    create :mark do
      description "Marks one draft chapter start on an eligible audiobook."

      accept [:position_ms]

      # Re-marking a position the book already has is not an error and never
      # a duplicate: the conflict on the book and position pair returns the
      # existing row. Nothing is updated, so the stored mark keeps its
      # original timestamps.
      upsert? true
      upsert_identity :unique_book_position
      upsert_fields []

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook whose master is marked. It is the only
        ordinary input besides the position: no caller chooses a path, a
        filename, a root or a duration. The action itself normalizes a
        malformed ID to the same refusal as an unknown ID.
        """
      end

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the master resolution and the probe use. Production
        leaves it unset and uses the configured root.
        """
      end

      change {ValidateMarkablePosition, []}
    end

    destroy :unmark do
      description """
      Unmarks one draft chapter start of a book that is still editable.
      Unmarking is gated by the same master eligibility as marking, so a
      stale page cannot keep editing a book whose master gained embedded
      chapters after it loaded.
      """

      argument :storage_root, :string do
        allow_nil? true
        public? false

        description """
        The storage root the master resolution and the probe use. Production
        leaves it unset and uses the configured root.
        """
      end

      change {ValidateUnmarkableBook, []}

      # The eligibility probe of the validation cannot run inside a database
      # query, so the destroy is not atomic — exactly like the probe of the
      # mark validation.
      require_atomic? false
    end

    read :list_for_book do
      description "Lists the draft chapter starts of one audiobook in playback order."

      argument :audiobook_id, :uuid_v7 do
        allow_nil? false

        description """
        The ID of the audiobook whose marks are listed. The list is sorted
        by position; the chapter numbers are derived from that order and are
        never stored.
        """
      end

      filter expr(audiobook_id == ^arg(:audiobook_id))

      prepare build(sort: [position_ms: :asc])
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :position_ms, :integer do
      allow_nil? false
      constraints min: 0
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
    identity :unique_book_position, [:audiobook_id, :position_ms]
  end
end
