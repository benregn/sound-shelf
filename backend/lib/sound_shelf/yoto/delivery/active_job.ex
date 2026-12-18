defmodule SoundShelf.Yoto.Delivery.ActiveJob do
  @moduledoc """
  The one shared definition of an active Yoto delivery job.

  A job is active when the `yoto` queue still owns it: its state is
  `available`, `scheduled`, `executing`, `retryable` or `suspended`,
  however old the job is. Terminal history (`completed`, `cancelled`,
  `discarded`) and absent history are not active. Only the delivery worker
  of the delivery queue whose arguments carry exactly this delivery ID
  matches; every other worker, queue and argument shape is unrelated.

  This single predicate is shared by the page's delivery-controls read and
  the uniqueness states of the transactional enqueue, so a job that one of
  them considers active is active for both of them. The atomic recovery
  guard cannot call it because Ash fragment templates must be literals; its
  SQL restates the same worker, queue and states by necessity. There is no
  age limit: an old job whose state is still active blocks retry exactly
  like a fresh one, because a database state alone never proves that the
  worker process stopped.

  A failed job read raises rather than answering "no active job": callers
  fail closed inside the action and transaction boundaries.
  """

  alias SoundShelf.ObanJobActivity

  @worker "SoundShelf.Yoto.DeliveryWorker"
  @queue "yoto"
  @active_states [:available, :scheduled, :executing, :retryable, :suspended]
  @active_state_strings Enum.map(@active_states, &Atom.to_string/1)

  @doc "The worker name that owns delivery jobs."
  @spec worker() :: String.t()
  def worker, do: @worker

  @doc "The active job states as the atoms Oban uniqueness uses."
  @spec active_states() :: [atom()]
  def active_states, do: @active_states

  @doc """
  Whether the queue still owns a delivery job for the delivery ID.

  A read failure raises: a failed read is never proof that no job is
  active, and the surrounding action or transaction boundary fails closed.
  """
  @spec active?(String.t()) :: boolean()
  def active?(delivery_id) when is_binary(delivery_id) do
    ObanJobActivity.active?(@queue, @worker, "delivery_id", delivery_id, @active_state_strings)
  end
end
