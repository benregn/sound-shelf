defmodule SoundShelf.Yoto.Delivery.ActiveJob do
  @moduledoc """
  The one shared definition of an active Yoto delivery job.

  A job is active when the `yoto` queue still owns it: its state is
  `available`, `scheduled`, `executing`, `retryable` or `suspended`,
  however old the job is. Terminal history (`completed`, `cancelled`,
  `discarded`) and absent history are not active. Only the delivery worker
  of the delivery queue whose arguments carry exactly this delivery ID
  matches; every other worker, queue and argument shape is unrelated.

  This single predicate is shared by the page's delivery-controls read, the
  recovery guard of the operator actions and the uniqueness states of the
  transactional enqueue, so a job that one of them considers active is
  active for all of them. There is no age limit: an old job whose state is
  still active blocks retry exactly like a fresh one, because a database
  state alone never proves that the worker process stopped.

  A failed job read raises rather than answering "no active job": callers
  fail closed inside the action and transaction boundaries.
  """

  alias SoundShelf.ObanJobActivity

  @worker "SoundShelf.Yoto.DeliveryWorker"
  @queue "yoto"
  @active_states [:available, :scheduled, :executing, :retryable, :suspended]
  @active_state_strings Enum.map(@active_states, &Atom.to_string/1)

  # The states as a SQL literal list. The list is a compile-time constant of
  # this module, never caller input, so it can be embedded in a fragment.
  @active_states_sql Enum.map_join(@active_state_strings, ", ", &"'#{&1}'")

  @doc "The worker name that owns delivery jobs."
  @spec worker() :: String.t()
  def worker, do: @worker

  @doc "The queue that owns delivery jobs."
  @spec queue() :: String.t()
  def queue, do: @queue

  @doc "The active job states as the atoms Oban uniqueness uses."
  @spec active_states() :: [atom()]
  def active_states, do: @active_states

  @doc "The active job states as the strings the database records."
  @spec active_state_strings() :: [String.t()]
  def active_state_strings, do: @active_state_strings

  @doc """
  Whether the queue still owns a delivery job for the delivery ID.

  A read failure raises: a failed read is never proof that no job is
  active, and the surrounding action or transaction boundary fails closed.
  """
  @spec active?(String.t()) :: boolean()
  def active?(delivery_id) when is_binary(delivery_id) do
    ObanJobActivity.active?(@queue, @worker, "delivery_id", delivery_id, @active_state_strings)
  end

  @doc """
  The SQL boolean expression of an active delivery job for one delivery ID.

  The fragment takes exactly one parameter, the delivery ID as text. It is
  shared verbatim between the delivery-controls read and the atomic
  recovery guard, so both name the same jobs.
  """
  @spec exists_sql() :: String.t()
  def exists_sql do
    "EXISTS (SELECT 1 FROM oban_jobs WHERE queue = '#{@queue}' AND worker = '#{@worker}' " <>
      "AND args->>'delivery_id' = ? AND state IN (#{@active_states_sql}))"
  end
end
