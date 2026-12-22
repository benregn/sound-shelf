defmodule SoundShelf.Library.ChapterWrite do
  @moduledoc """
  The transient chapter-write policy of one audiobook.

  This resource deliberately has no data layer state of its own: the write
  state of a book is stored nowhere. It is read from the facts that define
  it — the chapter job the queue owns, the terminal state that job reached
  and the chapters already present in the master. Its generic actions are
  the shared library interface to those derivations, so the review screen,
  the save action and the worker cannot drift into separate versions of the
  same truth.

  The write plan comes from the book's sorted draft positions alone. The
  chapters are numbered from one in playback order. An MP3 master keeps its
  first start where it was marked; an AAC/M4A master writes its first
  chapter at zero because the container cannot carry a nonzero first start.
  That file-content derivation lives in the media facade; the `write_plan`
  action is the review screen's thin Ash seam to the same truth.
  """

  use Ash.Resource, domain: SoundShelf.Library

  alias SoundShelf.Library.ChapterWrite.Actions.Lock
  alias SoundShelf.Library.ChapterWrite.Actions.State
  alias SoundShelf.Media

  actions do
    action :write_plan, {:array, :map} do
      description "Derives the chapters a write would carry from draft positions and the master's codec."

      argument :positions_ms, {:array, :integer} do
        allow_nil? false

        description """
        The draft positions in milliseconds. They are trusted server-side
        positions read from the book's marks, never a file path or a chapter
        list chosen by a client.
        """
      end

      argument :codec, :string do
        allow_nil? false

        description "The probed codec of the owned master."
      end

      run fn input, _context ->
        {:ok, Media.chapter_plan(input.arguments.positions_ms, input.arguments.codec)}
      end
    end

    action :state, State do
      description "Reads the transient queue state of one audiobook's chapter operation."

      argument :audiobook_id, :string do
        allow_nil? false

        description "The ID of the audiobook whose chapter operation is read."
      end

      run fn input, _context ->
        {:ok, State.resolve(input.arguments.audiobook_id)}
      end
    end

    action :lock, Lock do
      description "Locks the audiobook row inside the caller's transaction for chapter-write serialization."

      public? false

      argument :audiobook_id, :string do
        allow_nil? false

        description """
        The ID of the audiobook to lock. The lock is meaningful only inside
        the caller's transaction; it is an internal serialization primitive,
        never a standalone operation.
        """
      end

      run fn input, _context ->
        {:ok, Lock.run(input.arguments.audiobook_id)}
      end
    end

    action :backup_sweep_topic, :string do
      description "Names the PubSub topic announcing completed chapter-backup sweeps."

      run fn _input, _context ->
        {:ok, "library:chapter-backup-sweep"}
      end
    end
  end
end
