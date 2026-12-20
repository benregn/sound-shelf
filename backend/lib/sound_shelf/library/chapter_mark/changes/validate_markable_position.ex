defmodule SoundShelf.Library.ChapterMark.Changes.ValidateMarkablePosition do
  @moduledoc """
  Validates a draft chapter start against the audiobook's owned master.

  FFprobe must not run inside the short database transaction, so the master
  resolution and the probe run in a `before_transaction` hook. The validation
  reads the master itself: the probed duration and the embedded chapters are
  never ordinary input. Inside the transaction the change takes the same
  per-book row lock as the save enqueue and rechecks the queue there, so a
  mark cannot commit underneath a write that has already frozen the draft.

  The position is markable when the audiobook exists and is ready, when its
  owned master can be resolved and probed, when the master carries no
  embedded chapters and when the position is inside the probed duration. The
  beginning of the book is a valid start; a start at the very end of the
  audio or beyond it is refused. The master eligibility is the one every
  review edit shares; this change adds the position's own bounds to it.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidAttribute
  alias SoundShelf.Library.ChapterMark.Changes.MasterEligibility

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> cast_audiobook_id()
    |> Ash.Changeset.before_transaction(&validate_before_transaction/1)
    |> Ash.Changeset.before_action(fn changeset ->
      case validate_still_editable(changeset) do
        :ok -> changeset
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
  end

  defp validate_before_transaction(changeset) do
    case validate_position(changeset) do
      :ok ->
        after_probe_hook()
        revalidate_terminal_change(changeset)

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  defp revalidate_terminal_change(changeset) do
    case revalidate_terminal_write(changeset) do
      {:ok, terminal_write_id} ->
        Ash.Changeset.put_context(
          changeset,
          :chapter_write_terminal_write_id,
          terminal_write_id
        )

      {:error, error} ->
        Ash.Changeset.add_error(changeset, error)
    end
  end

  # The ID arrives as a string so malformed input receives the same bounded
  # not-found refusal as an unknown ID rather than a type-cast error.
  defp cast_audiobook_id(changeset) do
    case Ash.Changeset.get_argument(changeset, :audiobook_id) do
      nil ->
        changeset

      audiobook_id when is_binary(audiobook_id) ->
        case Ecto.UUID.cast(audiobook_id) do
          {:ok, uuid} -> Ash.Changeset.change_attribute(changeset, :audiobook_id, uuid)
          :error -> Ash.Changeset.add_error(changeset, refusal(:audiobook_id, :not_found))
        end
    end
  end

  defp validate_position(changeset) do
    case Ash.Changeset.get_attribute(changeset, :audiobook_id) do
      nil ->
        {:error, refusal(:audiobook_id, :not_found)}

      audiobook_id ->
        case MasterEligibility.verify(audiobook_id, storage_root(changeset)) do
          {:ok, media} -> within_duration(changeset, media)
          {:error, code} -> {:error, refusal(:audiobook_id, code)}
        end
    end
  end

  # A terminal write may already have replaced the file before it failed.
  # When one is present the actual master is probed again here, still outside
  # the transaction, and the terminal job identity is carried into the locked
  # recheck. A different terminal write there means this probe is obsolete.
  defp revalidate_terminal_write(changeset) do
    case Ash.Changeset.get_attribute(changeset, :audiobook_id) do
      nil ->
        {:error, refusal(:audiobook_id, :not_found)}

      audiobook_id ->
        case MasterEligibility.revalidate_terminal_write(audiobook_id, storage_root(changeset)) do
          {:ok, terminal_write_id} -> {:ok, terminal_write_id}
          {:error, code} -> {:error, refusal(:audiobook_id, code)}
        end
    end
  end

  # Test seam only: a controlled race can pause after the outside-transaction
  # probe and before the transaction begins. Production never installs it.
  defp after_probe_hook do
    case Process.get({__MODULE__, :after_probe}) do
      fun when is_function(fun, 0) -> fun.()
      _none -> :ok
    end
  end

  # The transaction recheck takes the per-book row lock before the insert.
  # A save serialized before this mark is then already visible in the queue,
  # so the edit is refused instead of committing underneath the frozen write.
  defp validate_still_editable(changeset) do
    case Ash.Changeset.get_attribute(changeset, :audiobook_id) do
      nil ->
        {:error, refusal(:audiobook_id, :not_found)}

      audiobook_id ->
        case MasterEligibility.verify_still_editable(
               audiobook_id,
               changeset.context[:chapter_write_terminal_write_id]
             ) do
          :ok -> :ok
          {:error, code} -> {:error, refusal(:audiobook_id, code)}
        end
    end
  end

  # The position is checked against the master's own probed duration. The
  # beginning of the book is a valid start. A start at the very end of the
  # audio begins no playback, so it is refused with everything beyond it.
  defp within_duration(changeset, media) do
    position_ms = Ash.Changeset.get_attribute(changeset, :position_ms)
    duration = Map.get(media, :duration)

    cond do
      not is_integer(position_ms) ->
        {:error, refusal(:position_ms, :out_of_duration)}

      not is_number(duration) or duration <= 0 ->
        {:error, refusal(:audiobook_id, :invalid_media)}

      position_ms >= 0 and position_ms < duration * 1000 ->
        :ok

      true ->
        {:error, refusal(:position_ms, :out_of_duration)}
    end
  end

  defp storage_root(changeset), do: Ash.Changeset.get_argument(changeset, :storage_root)

  defp refusal(field, :out_of_duration) do
    InvalidAttribute.exception(
      field: field,
      message: "must be within the master's probed duration",
      vars: [code: :out_of_duration]
    )
  end

  defp refusal(field, code) do
    InvalidAttribute.exception(
      field: field,
      message: MasterEligibility.message(code),
      vars: [code: code]
    )
  end
end
