defmodule SoundShelf.Library.Audiobook.Actions.SaveChapters do
  @moduledoc """
  The trusted start of one audiobook's chapter write.

  The audiobook ID is the only ordinary input. No caller chooses a path, a
  file, a chapter list or a job: the write belongs to the book's own draft
  marks, and the job carries nothing but the ID.

  The action reads the truth before it starts anything:

  - the book must be eligible for review edits — existing, ready, owned and
    probeable, without embedded chapters and without a write the queue
    still owns — because the write produces exactly the embedded chapters
    the eligibility refuses, and a second write is never started;
  - the book must carry at least one draft mark, because a write without
    chapters is no write at all.

  The job is unique on the book for as long as the queue owns it. The
  eligibility check refuses a second save first; the unique insert is the
  backstop that makes the race honest, and its conflict is the same saving
  refusal either way.

  Nothing about the record changes: the write state is derived, never
  stored. The queue owning the job is the saving state, the embedded
  chapters the write produces are the saved state, and a book with neither
  is a draft. A refusal is an outcome of the result; a failure of the
  machinery itself is an error, never an outcome that looks like a clean
  refusal.
  """

  use Ash.TypedStruct

  alias SoundShelf.Library
  alias SoundShelf.Library.ChapterMark.Changes.MasterEligibility
  alias SoundShelf.Library.ChapterWriteWorker
  alias SoundShelf.Repo

  require Logger

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [
        one_of: [
          :started,
          :no_marks,
          :not_found,
          :not_ready,
          :master_unavailable,
          :invalid_media,
          :embedded_chapters,
          :saving
        ]
      ]
  end

  @doc """
  Starts the chapter write of one audiobook, or refuses it with the fixed
  outcome of the truth that refuses it.
  """
  @spec run(String.t(), String.t() | nil) :: {:ok, struct()} | {:error, atom()}
  def run(audiobook_id, storage_root) when is_binary(audiobook_id) do
    case save(audiobook_id, storage_root) do
      :ok -> {:ok, struct!(__MODULE__, outcome: :started)}
      {:refused, outcome} -> {:ok, struct!(__MODULE__, outcome: outcome)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp save(audiobook_id, storage_root) do
    with :ok <- eligible(audiobook_id, storage_root) do
      locked_save(audiobook_id)
    end
  end

  # The per-book row lock serializes the save with every mark transaction
  # that takes the same lock. The queue is rechecked inside it, the draft is
  # read there, and the job is inserted in the same transaction: a mark that
  # commits first is included in that draft, and a mark serialized after the
  # save sees the queued write in its own locked recheck and is refused.
  defp locked_save(audiobook_id) do
    case Repo.transaction(fn -> save_inside_lock(audiobook_id) end) do
      {:ok, result} -> result
      {:error, _rollback} -> {:error, :save_failed}
    end
  end

  defp save_inside_lock(audiobook_id) do
    with :ok <- lock_for_update(audiobook_id),
         :ok <- unfrozen(audiobook_id),
         :ok <- locked_save_hook(),
         :ok <- marked(audiobook_id) do
      enqueue(audiobook_id)
    end
  end

  defp lock_for_update(audiobook_id) do
    case Library.lock_chapter_write(audiobook_id) do
      {:ok, %{outcome: :locked}} -> :ok
      {:ok, %{outcome: :not_found}} -> {:error, :not_found}
    end
  end

  defp unfrozen(audiobook_id) do
    {:ok, state} = Library.chapter_write_state(audiobook_id)

    if state.draft_frozen do
      {:refused, :saving}
    else
      :ok
    end
  end

  # Test seam only: a controlled race can pause inside the serialization
  # point. Production never installs the hook.
  defp locked_save_hook do
    case Process.get({__MODULE__, :locked_save}) do
      fun when is_function(fun, 0) -> fun.()
      _none -> :ok
    end
  end

  # The write-side eligibility is the one every review edit shares. Its
  # saving refusal covers the second write: the queue already owning the
  # book's job means the write is in flight.
  defp eligible(audiobook_id, storage_root) do
    case MasterEligibility.verify(audiobook_id, storage_root) do
      {:ok, _media} -> :ok
      {:error, code} -> {:refused, code}
    end
  end

  # A write without chapters is no write at all, so a book without draft
  # marks has nothing to save. A list that cannot be read is a failure of
  # the machinery, never the no-marks refusal.
  defp marked(audiobook_id) do
    case Library.list_chapter_marks(audiobook_id) do
      {:ok, []} -> {:refused, :no_marks}
      {:ok, _marks} -> :ok
      {:error, _error} -> {:error, :marks_unavailable}
    end
  end

  # The job carries nothing but the audiobook ID. The worker, the queue and
  # the three attempts are the worker's own defaults. An active job for the
  # same book is a conflict — the race the eligibility check cannot close —
  # and it is the same saving refusal either way. A refused insert is a
  # failure of the machinery: nothing started, and nothing is wedged.
  defp enqueue(audiobook_id) do
    job = ChapterWriteWorker.new(%{"audiobook_id" => audiobook_id})

    case Oban.insert(job) do
      {:ok, %{conflict?: false}} ->
        :ok

      {:ok, %{conflict?: true}} ->
        {:refused, :saving}

      {:error, _changeset} ->
        Logger.warning("chapter_write_enqueue_failed event=chapter_write_enqueue_failed id=#{audiobook_id}")

        {:error, :enqueue_failed}
    end
  end
end
