defmodule SoundShelf.Library.ChapterWrite do
  @moduledoc """
  The chapter-write policy the save job and the review screen share.

  The write state of a book is stored nowhere. It is read from the facts
  that define it: a book is saving while the queue still owns its chapter
  write job, it is saved when its master carries embedded chapters — the
  eligibility probe already treats them as the finished state — and it is
  a draft otherwise. A crashed writer never wedges the book, because the
  rescued job's retry probes the master and finishes or fails honestly.

  The chapters written to the file come from the book's sorted draft marks
  alone. Their titles are the sequential `Chapter 1`, `Chapter 2`, … the
  review screen already derives from the playback order, so the listener
  reads exactly what the file will carry. An MP3 master keeps its first
  start where it was marked. An AAC/M4A master writes its first chapter at
  zero no matter where the first mark sits, because the container cannot
  carry a nonzero first start — the first chapter keeps its title and no
  extra chapter is invented.
  """

  import Ecto.Query

  alias SoundShelf.Repo

  @worker "SoundShelf.Library.ChapterWriteWorker"
  @queue "chapters"

  # The states the queue still owns: the write of the book is not over. A
  # retryable or scheduled job is a write in flight exactly like an
  # executing one, so the draft stays frozen through the backoff.
  @active_states ["available", "scheduled", "executing", "retryable", "suspended"]

  @doc """
  Derives the chapters the write would carry from the draft marks.

  The marks are sorted by position, numbered from one in playback order and
  converted to the seconds the media preparation expects. The codec decides
  the first start: MP3 preserves it, AAC/M4A writes zero. The result feeds
  both the write itself and the review the listener confirms, so both quote
  the same times.
  """
  @spec chapters_for_marks([%{position_ms: integer()}], String.t()) :: [map()]
  def chapters_for_marks(marks, codec) when is_list(marks) do
    chapters =
      marks
      |> Enum.sort_by(& &1.position_ms)
      |> Enum.with_index(1)
      |> Enum.map(fn {mark, number} ->
        %{start: mark.position_ms / 1000, title: "Chapter #{number}"}
      end)

    adjust_first_start(chapters, codec)
  end

  # The AAC/M4A muxer writes the first chapter at zero no matter which start
  # the metadata carries, so the write plan starts there too: the file then
  # carries exactly what the listener reviewed, and the first chapter keeps
  # its title instead of inventing an extra one.
  defp adjust_first_start([first | rest], "aac"), do: [%{first | start: 0.0} | rest]
  defp adjust_first_start(chapters, _codec), do: chapters

  @doc """
  Whether the queue still owns a chapter write job for the audiobook.

  While this is true the draft is frozen: marking and unmarking are refused,
  because the write in flight belongs to the marks it was started from. The
  check reads the queue itself, so a crashed writer is rescuable instead of
  wedged: the rescued job keeps the freeze until it finishes or fails.
  """
  @spec saving?(String.t()) :: boolean()
  def saving?(audiobook_id) when is_binary(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] == ^audiobook_id,
        where: job.state in ^@active_states,
        limit: 1
      )

    Repo.exists?(query)
  end

  @doc """
  Locks the audiobook row for the duration of the caller's transaction.

  Mark commits and save enqueues both take this one per-book row lock before
  they commit. The lock is the serialization point that makes their ordering
  total: either a mark is already committed when the save reads the draft, or
  the save is already queued when the mark rechecks the draft inside the same
  lock. The lock itself is only the audiobook row; no filesystem work belongs
  inside either transaction.
  """
  @spec lock_for_update(String.t()) :: :ok | {:error, :not_found}
  def lock_for_update(audiobook_id) when is_binary(audiobook_id) do
    query =
      from(audiobook in SoundShelf.Library.Audiobook,
        where: audiobook.id == ^audiobook_id,
        select: audiobook.id,
        lock: "FOR UPDATE"
      )

    case Repo.one(query) do
      nil -> {:error, :not_found}
      _id -> :ok
    end
  end

  @doc """
  Whether the latest chapter operation still freezes draft edits.

  An active write or restore freezes the draft. A completed write also freezes
  it even after the queue releases the job, because the file now carries the
  embedded chapters that make it read-only; this closes the narrow race where
  a fast worker settles before an edit that was serialized behind the save
  rechecks the queue. A completed restore is editable again, and a discarded
  or cancelled job freezes nothing.
  """
  @spec draft_frozen?(String.t()) :: boolean()
  def draft_frozen?(audiobook_id) when is_binary(audiobook_id) do
    case latest_job(audiobook_id) do
      %{state: state} when state in @active_states ->
        true

      %{state: "completed", args: args} ->
        operation(args) == :write

      _settled_or_missing ->
        false
    end
  end

  @doc """
  The operation whose latest job ended in a terminal failure.

  The file remains the authoritative state of the book; this answer is only
  the bounded failure signal of the last background operation. A discarded
  write or restore means every attempt ended without the operation finishing.
  A later active, completed, cancelled or missing job replaces the signal, so
  a stale failure never hides the newer truth.
  """
  @spec terminal_failure(String.t()) :: :write | :restore | nil
  def terminal_failure(audiobook_id) when is_binary(audiobook_id) do
    case latest_job(audiobook_id) do
      %{state: "discarded", args: args} -> operation(args)
      _latest -> nil
    end
  end

  defp latest_job(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] == ^audiobook_id,
        order_by: [desc: job.id],
        select: %{state: job.state, args: job.args},
        limit: 1
      )

    Repo.one(query)
  end

  defp operation(%{"operation" => "restore"}), do: :restore
  defp operation(_args), do: :write

  @doc """
  The operation the queue still owns for the audiobook.

  Jobs written before the restore existed carry only the audiobook ID; their
  missing operation is the original chapter write. The answer is `:restore`
  only for the validated restore operation. With no active job there is no
  operation. The queue is the same truth `saving?/1` reads, so a crashed
  writer or restorer keeps its operation visible until the job finishes or
  fails.
  """
  @spec active_operation(String.t()) :: :write | :restore | nil
  def active_operation(audiobook_id) when is_binary(audiobook_id) do
    query =
      from(job in Oban.Job,
        where: job.worker == @worker and job.queue == @queue,
        where: job.args["audiobook_id"] == ^audiobook_id,
        where: job.state in ^@active_states,
        select: job.args,
        limit: 1
      )

    case Repo.one(query) do
      nil -> nil
      %{"operation" => "restore"} -> :restore
      _write_args -> :write
    end
  end
end
