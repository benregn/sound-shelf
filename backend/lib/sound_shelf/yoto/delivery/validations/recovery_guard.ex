defmodule SoundShelf.Yoto.Delivery.Validations.RecoveryGuard do
  @moduledoc """
  The persisted-state guard of the two operator recovery actions.

  Both conditions are part of the atomic update statement itself, so they
  are evaluated inside its transaction against the write's own snapshot:

  - no active delivery job for the delivery, however old — the shared
    predicate of `SoundShelf.Yoto.Delivery.ActiveJob`, keyed by the ID of
    the row being updated. A database state never proves that a worker
    process stopped, so the operator must verify that separately; this
    guard refuses whatever the queue still owns at the instant of the
    write. The refusal is the bounded distinct `active_job` code. If the
    statement itself fails, the transaction writes nothing: the guard
    fails closed.
  - no existing playlist association on the persisted row — a confirmed
    attach never overwrites an association, and a confirmed-absence retry
    never discards one.

  The atomic validations are the whole implementation: with
  `require_atomic?` the actions never run a non-atomic fallback, so there
  is no second Elixir path that could drift from them.
  """

  use Ash.Resource.Validation

  import Ash.Expr

  alias Ash.Error.Changes.InvalidArgument

  @impl Ash.Resource.Validation
  def init(opts), do: {:ok, opts}

  # The fragment templates are plain literals because Ash refuses anything
  # else as injection protection. Their worker, queue and states are the
  # compile-time constants of the shared predicate in
  # SoundShelf.Yoto.Delivery.ActiveJob; `exists_sql/0` there builds the same
  # text from the canonical list, and the recovery tests assert that the
  # two never drift apart. The only query parameter is the delivery ID of
  # the row being updated, as text.
  @impl Ash.Resource.Validation
  def atomic(changeset, _opts, _context) do
    delivery_id = changeset.data.id

    [
      {:atomic, [],
       expr(
         fragment(
           "EXISTS (SELECT 1 FROM oban_jobs WHERE queue = 'yoto' AND worker = 'SoundShelf.Yoto.DeliveryWorker' AND args->>'delivery_id' = ? AND state IN ('available', 'scheduled', 'executing', 'retryable', 'suspended'))",
           ^delivery_id
         )
       ), refusal(:active_job, "a delivery job for this audiobook is still active")},
      {:atomic, [],
       expr(
         fragment(
           "EXISTS (SELECT 1 FROM yoto_deliveries WHERE id::text = ? AND playlist_id IS NOT NULL)",
           ^delivery_id
         )
       ), refusal(:playlist_attached, "the delivery already has a playlist association")}
    ]
  end

  defp refusal(code, message) do
    expr(
      error(^InvalidArgument, %{
        field: :audiobook_id,
        message: ^message,
        vars: %{code: ^code}
      })
    )
  end
end
