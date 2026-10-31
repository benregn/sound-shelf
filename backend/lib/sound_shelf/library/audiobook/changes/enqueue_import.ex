defmodule SoundShelf.Library.Audiobook.Changes.EnqueueImport do
  @moduledoc """
  Starts the import job of an audiobook inside the action's own transaction.

  The job carries nothing but the audiobook ID. Its worker, its queue and its
  three attempts are the worker's own defaults, and Oban's repo is the same
  repo as the action's transaction, so the insert joins that transaction. A
  record and its job commit together or not at all: a worker never finds a
  job without its record, and a record never starts an import without a job.

  An active job for the same identity is a conflict. The action is refused
  and its own changes are rolled back, so an audiobook never owns two active
  import jobs. A refused insert rolls the changes back as well.

  The change is atomic compatible: it adds the same hook to an atomic
  changeset as to an ordinary one, so the action keeps its persisted state
  guard and its own transaction.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Invalid
  alias SoundShelf.Library.ImportWorker

  require Logger

  # An active job is one the queue still owns: available, scheduled,
  # executing, retryable or suspended. The period is infinite, so an active
  # job blocks a second one for as long as it is active.
  @unique_states [:available, :scheduled, :executing, :retryable, :suspended]

  @impl Ash.Resource.Change
  def change(changeset, opts, _context) do
    attach(changeset, opts)
  end

  @impl Ash.Resource.Change
  def atomic(changeset, opts, _context) do
    {:atomic, attach(changeset, opts), %{}}
  end

  # The hook runs inside the action's transaction, after the action's own
  # changes. It starts the import of the record the action just wrote.
  defp attach(changeset, opts) do
    Ash.Changeset.after_action(changeset, fn _changeset, record -> enqueue(record, opts) end)
  end

  # The job carries nothing but the audiobook ID. The worker, the queue and
  # the three attempts are the worker's own defaults. Oban's repo is
  # `SoundShelf.Repo`, the same repo as the action's transaction, so the
  # insert joins that transaction.
  #
  # An active job for this identity is a conflict, and a refused insert is
  # a failure. Both return an error, which rolls the action's own changes
  # back with the job.
  defp enqueue(record, opts) do
    job =
      ImportWorker.new(%{"audiobook_id" => record.id},
        unique: [
          fields: [:args, :queue, :worker],
          keys: [:audiobook_id],
          period: :infinity,
          states: @unique_states
        ]
      )

    case Oban.insert(job) do
      {:ok, %{conflict?: false}} -> {:ok, record}
      {:ok, %{conflict?: true}} -> {:error, conflict_error(opts)}
      {:error, _changeset} -> refuse_enqueue(record)
    end
  rescue
    _exception -> refuse_enqueue(record)
  end

  # An active job for this identity already exists, so the action is refused
  # and its changes are rolled back.
  defp conflict_error(opts) do
    Invalid.exception(
      errors: [
        InvalidArgument.exception(
          field: Keyword.get(opts, :conflict_field, :id),
          message: "an import job for this audiobook is already active"
        )
      ]
    )
  end

  # The job could not be inserted, so the action is refused and its changes
  # are rolled back. The report carries the generated identity only.
  defp refuse_enqueue(record) do
    Logger.warning("import_enqueue_failed event=import_enqueue_failed id=#{record.id}")

    {:error,
     Invalid.exception(
       errors: [
         InvalidArgument.exception(
           field: :id,
           message: "the import job of this audiobook could not be started"
         )
       ]
     )}
  end
end
