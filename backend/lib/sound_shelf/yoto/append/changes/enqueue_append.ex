defmodule SoundShelf.Yoto.Append.Changes.EnqueueAppend do
  @moduledoc """
  Starts the append job inside the action's own transaction.

  The job carries only the append ID. It uses the serial `yoto` queue and
  one attempt. Oban's uniqueness guard covers every active state forever,
  so terminal history never blocks a deliberate new request while an
  active job always does. The row and its job commit together or not
  at all.

  The pair uniqueness index is the primary duplicate guard. Translate its
  raw constraint into the fixed refusal callers can act on.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Invalid
  alias SoundShelf.Yoto.Append.ActiveJob

  require Logger

  @worker ActiveJob.worker()
  @active_states ActiveJob.active_states()

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.after_action(fn _changeset, record -> enqueue(record) end)
    |> Ash.Changeset.after_transaction(fn _changeset, result -> rewrite_duplicate(result) end)
  end

  defp enqueue(record) do
    job =
      Oban.Job.new(%{"append_id" => record.id},
        worker: @worker,
        queue: :yoto,
        max_attempts: 1,
        unique: [
          period: :infinity,
          states: @active_states,
          keys: [:append_id]
        ]
      )

    case insert(job) do
      {:ok, inserted} ->
        if inserted.conflict? do
          {:error, conflict_error()}
        else
          {:ok, record}
        end

      {:error, _changeset} ->
        refuse_enqueue(record)
    end
  end

  # Test seam only: the locked insertion is injected through the process
  # dictionary, the same pattern as the Req test seams. Production always
  # uses Oban.insert/1.
  defp insert(job) do
    case Process.get({__MODULE__, :insert}) do
      fun when is_function(fun, 1) -> fun.(job)
      _none -> Oban.insert(job)
    end
  end

  defp conflict_error do
    Invalid.exception(
      errors: [
        InvalidArgument.exception(
          field: :audiobook_id,
          message: "an append job for this audiobook is already active",
          vars: [code: :active_job]
        )
      ]
    )
  end

  defp refuse_enqueue(record) do
    Logger.warning("event=append_enqueue_failed id=#{record.id}")

    {:error,
     Invalid.exception(
       errors: [
         InvalidArgument.exception(
           field: :audiobook_id,
           message: "the append job of this audiobook could not be started",
           vars: [code: :job_not_started]
         )
       ]
     )}
  end

  defp rewrite_duplicate({:error, error} = result) do
    if duplicate_pair?(error) do
      {:error,
       Invalid.exception(
         errors: [
           InvalidArgument.exception(
             field: :audiobook_id,
             message: "this audiobook already has an unsettled append to this playlist",
             vars: [code: :duplicate]
           )
         ]
       )}
    else
      result
    end
  end

  defp rewrite_duplicate(result), do: result

  defp duplicate_pair?(%{private_vars: vars}) when is_list(vars) do
    vars[:constraint] == "yoto_appends_unsettled_pair"
  end

  defp duplicate_pair?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &duplicate_pair?/1)
  end

  defp duplicate_pair?(_error), do: false
end
