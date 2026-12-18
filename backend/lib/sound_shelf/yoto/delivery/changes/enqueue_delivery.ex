defmodule SoundShelf.Yoto.Delivery.Changes.EnqueueDelivery do
  @moduledoc """
  Starts the delivery job inside the action's own transaction.

  The job carries only the delivery ID. It uses the serial `yoto` queue and
  one attempt. Oban's uniqueness guard covers every active state forever, so
  terminal history never blocks a deliberate retry while an active job always
  does. The row and its job commit together or not at all.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Invalid
  alias SoundShelf.Yoto.Delivery.ActiveJob

  require Logger

  # The worker and the active states are the shared predicate of
  # SoundShelf.Yoto.Delivery.ActiveJob: the uniqueness guard covers exactly
  # the jobs the page read and the recovery guard consider active.
  @worker ActiveJob.worker()
  @active_states ActiveJob.active_states()

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    attach(changeset)
  end

  @impl Ash.Resource.Change
  def atomic(changeset, _opts, _context) do
    {:atomic, attach(changeset), %{}}
  end

  defp attach(changeset) do
    changeset
    |> Ash.Changeset.after_action(fn _changeset, record -> enqueue(record) end)
    |> Ash.Changeset.after_transaction(fn _changeset, result -> rewrite_duplicate(result) end)
  end

  defp enqueue(record) do
    job =
      Oban.Job.new(%{"delivery_id" => record.id},
        worker: @worker,
        queue: :yoto,
        max_attempts: 1,
        unique: [
          period: :infinity,
          states: @active_states,
          keys: [:delivery_id]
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
          message: "a delivery job for this audiobook is already active",
          vars: [code: :active_job]
        )
      ]
    )
  end

  defp refuse_enqueue(record) do
    Logger.warning("event=delivery_enqueue_failed id=#{record.id}")

    {:error,
     Invalid.exception(
       errors: [
         InvalidArgument.exception(
           field: :audiobook_id,
           message: "the delivery job of this audiobook could not be started",
           vars: [code: :job_not_started]
         )
       ]
     )}
  end

  # The database audiobook identity is the primary duplicate guard. Translate
  # its raw constraint into the fixed refusal callers can act on; the unsafe
  # provider-independent duplicate never exposes the database detail.
  defp rewrite_duplicate({:error, error} = result) do
    if duplicate_identity?(error) do
      {:error,
       Invalid.exception(
         errors: [
           InvalidArgument.exception(
             field: :audiobook_id,
             message: "this audiobook already has a delivery; use retry",
             vars: [code: :duplicate]
           )
         ]
       )}
    else
      result
    end
  end

  defp rewrite_duplicate(result), do: result

  defp duplicate_identity?(%{private_vars: vars}) when is_list(vars) do
    vars[:constraint] == "yoto_deliveries_unique_audiobook_index"
  end

  defp duplicate_identity?(%{errors: errors}) when is_list(errors) do
    Enum.any?(errors, &duplicate_identity?/1)
  end

  defp duplicate_identity?(_error), do: false
end
