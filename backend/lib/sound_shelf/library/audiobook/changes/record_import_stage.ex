defmodule SoundShelf.Library.Audiobook.Changes.RecordImportStage do
  @moduledoc """
  Records the import-stage milestone one trusted Oban attempt observed.

  The snapshot is deliberately small and fixed: the stage, the persisted job
  identity and the time the milestone was reached. It is an observation for
  presentation, never a recovery checkpoint or proof that the named work is
  still active.

  The atomic update compares the persisted snapshot in the same write. A
  valid identical observation of the same attempt is left untouched, while an
  identity older than the stored one is refused. Only a valid stored identity
  orders writes, so absent or malformed history cannot block a fresh trusted
  observation.
  """

  use Ash.Resource.Change

  import Ash.Expr

  alias Ash.Error.Changes.InvalidArgument

  # The fixed stages an import observation may record. The read side accepts
  # exactly this list, so a stored stage is never unreadable.
  @stages [
    :acquiring,
    :preparing,
    :encoding,
    :checking_candidate,
    :publishing,
    :checking_published,
    :checking_existing
  ]

  @doc "The stages an import observation may record."
  def stages, do: @stages

  @canonical_time_shape "^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9][.][0-9]{6}Z$"

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    case identity(changeset) do
      {:ok, identity} ->
        case freshness(changeset.data.import_stage, identity) do
          :same ->
            changeset

          :stale ->
            Ash.Changeset.add_error(changeset, stale_error())

          :fresh ->
            Ash.Changeset.force_change_attribute(changeset, :import_stage, snapshot(identity))
        end

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # PostgreSQL 18 soft timestamp validation:
  # https://www.postgresql.org/docs/18/functions-info.html#FUNCTIONS-INFO-VALIDITY-TABLE
  @impl Ash.Resource.Change
  def atomic(changeset, _opts, _context) do
    with {:ok, identity} <- identity(changeset) do
      snapshot = snapshot(identity)
      job_id = Integer.to_string(identity.job_id)
      attempt = Integer.to_string(identity.attempt)
      stage = Atom.to_string(identity.stage)

      atomics = %{
        import_stage:
          expr(
            fragment(
              "CASE WHEN import_stage IS NOT NULL AND jsonb_typeof(import_stage->'job_id') = 'number' AND (import_stage->>'job_id') ~ '^[1-9][0-9]{0,17}$' AND jsonb_typeof(import_stage->'attempt') = 'number' AND (import_stage->>'attempt') ~ '^[1-9][0-9]{0,8}$' AND (import_stage->>'attempted_at') ~ ? AND pg_input_is_valid(import_stage->>'attempted_at', 'timestamptz') AND (import_stage->>'reached_at') ~ ? AND pg_input_is_valid(import_stage->>'reached_at', 'timestamptz') AND (import_stage->>'stage') = ? AND (import_stage->>'job_id') = ? AND (import_stage->>'attempt') = ? AND (import_stage->>'attempted_at') = ? THEN import_stage ELSE ?::jsonb END",
              ^@canonical_time_shape,
              ^@canonical_time_shape,
              ^stage,
              ^job_id,
              ^attempt,
              ^identity.attempted_at,
              ^snapshot
            )
          )
      }

      {:atomic, atomics, stale_validation(identity)}
    end
  end

  # The fixed snapshot uses string keys because the map is persisted as JSON.
  # Both timestamps are canonical UTC microsecond ISO 8601 strings, so exact
  # string equality is also exact time equality.
  defp snapshot(identity) do
    %{
      "stage" => Atom.to_string(identity.stage),
      "job_id" => identity.job_id,
      "attempt" => identity.attempt,
      "attempted_at" => identity.attempted_at,
      "reached_at" => canonical_timestamp(DateTime.utc_now())
    }
  end

  defp identity(changeset) do
    with :ok <- exact_arguments(changeset),
         {:ok, stage} <- stage(changeset),
         {:ok, job_id} <- positive_integer(changeset, :job_id),
         {:ok, attempt} <- positive_integer(changeset, :attempt),
         {:ok, attempted_at} <- attempted_at(changeset) do
      {:ok,
       %{
         stage: stage,
         job_id: job_id,
         attempt: attempt,
         attempted_at: canonical_timestamp(attempted_at)
       }}
    end
  end

  defp exact_arguments(changeset) do
    keys = Map.keys(changeset.arguments)

    if Enum.sort(keys) == [:attempt, :attempted_at, :job_id, :stage] do
      :ok
    else
      {:error, invalid_error(:arguments)}
    end
  end

  defp argument(changeset, field) do
    case Ash.Changeset.fetch_argument(changeset, field) do
      {:ok, value} -> {:ok, value}
      :error -> {:error, invalid_error(field)}
    end
  end

  defp stage(changeset) do
    case argument(changeset, :stage) do
      {:ok, stage} when stage in @stages -> {:ok, stage}
      _invalid -> {:error, invalid_error(:stage)}
    end
  end

  defp positive_integer(changeset, field) do
    case argument(changeset, field) do
      {:ok, value} when is_integer(value) and value > 0 -> {:ok, value}
      _invalid -> {:error, invalid_error(field)}
    end
  end

  defp attempted_at(changeset) do
    case argument(changeset, :attempted_at) do
      {:ok, %DateTime{microsecond: {_microsecond, 6}, utc_offset: 0, std_offset: 0} = attempted_at} ->
        {:ok, attempted_at}

      _invalid ->
        {:error, invalid_error(:attempted_at)}
    end
  end

  # The in-memory comparison is the same ordering the atomic SQL applies.
  # The atomic path is the production path; this implementation keeps a
  # non-atomic changeset truthful when one is built directly.
  defp freshness(stored, identity) do
    case stored_identity(stored) do
      nil ->
        :fresh

      stored ->
        stored_key = {stored.job_id, stored.attempt, stored.attempted_at}
        incoming_key = {identity.job_id, identity.attempt, identity.attempted_at}

        cond do
          stored_key > incoming_key ->
            :stale

          stored_key == incoming_key and stored.stage == Atom.to_string(identity.stage) ->
            :same

          true ->
            :fresh
        end
    end
  end

  defp stored_identity(stored) when is_map(stored) do
    with %{
           "stage" => stage,
           "job_id" => job_id,
           "attempt" => attempt,
           "attempted_at" => attempted_at,
           "reached_at" => reached_at
         }
         when is_binary(stage) and is_integer(job_id) and job_id > 0 and is_integer(attempt) and
                attempt > 0 and is_binary(attempted_at) and is_binary(reached_at) <- stored,
         true <- canonical_time?(attempted_at),
         true <- canonical_time?(reached_at) do
      %{stage: stage, job_id: job_id, attempt: attempt, attempted_at: attempted_at}
    else
      _malformed -> nil
    end
  end

  defp stored_identity(_stored), do: nil

  defp canonical_time?(time) when is_binary(time) do
    String.match?(time, Regex.compile!(@canonical_time_shape)) and
      match?({:ok, _time, 0}, DateTime.from_iso8601(time))
  end

  # A persisted valid observation with a newer identity makes the write stale.
  # Identical identities are not stale: a later real branch of the same attempt
  # may record its own milestone, and the assignment expression keeps an exact
  # valid duplicate untouched. Bounded shapes precede every numeric cast.
  defp stale_validation(identity) do
    job_id = identity.job_id
    attempt = identity.attempt
    attempted_at = identity.attempted_at

    condition =
      expr(
        fragment(
          "CASE WHEN import_stage IS NOT NULL AND jsonb_typeof(import_stage->'job_id') = 'number' AND (import_stage->>'job_id') ~ '^[1-9][0-9]{0,17}$' AND jsonb_typeof(import_stage->'attempt') = 'number' AND (import_stage->>'attempt') ~ '^[1-9][0-9]{0,8}$' AND (import_stage->>'attempted_at') ~ ? AND pg_input_is_valid(import_stage->>'attempted_at', 'timestamptz') AND (import_stage->>'reached_at') ~ ? AND pg_input_is_valid(import_stage->>'reached_at', 'timestamptz') THEN ((import_stage->>'job_id')::bigint > ? OR ((import_stage->>'job_id')::bigint = ? AND (import_stage->>'attempt')::integer > ?) OR ((import_stage->>'job_id')::bigint = ? AND (import_stage->>'attempt')::integer = ? AND (import_stage->>'attempted_at') > ?)) ELSE FALSE END",
          ^@canonical_time_shape,
          ^@canonical_time_shape,
          ^job_id,
          ^job_id,
          ^attempt,
          ^job_id,
          ^attempt,
          ^attempted_at
        )
      )

    [{:atomic, [:import_stage], condition, stale_error_expr()}]
  end

  defp stale_error_expr do
    expr(
      error(^InvalidArgument, %{
        field: :job_id,
        message: "is older than the recorded import attempt"
      })
    )
  end

  defp stale_error do
    InvalidArgument.exception(
      field: :job_id,
      message: "is older than the recorded import attempt"
    )
  end

  defp invalid_error(field) do
    InvalidArgument.exception(
      field: field,
      message: "must be a valid import execution identity"
    )
  end

  defp canonical_timestamp(%DateTime{} = time) do
    time
    |> DateTime.truncate(:microsecond)
    |> DateTime.to_iso8601()
  end
end
