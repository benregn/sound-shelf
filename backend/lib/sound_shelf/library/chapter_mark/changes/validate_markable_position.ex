defmodule SoundShelf.Library.ChapterMark.Changes.ValidateMarkablePosition do
  @moduledoc """
  Validates a draft chapter start against the audiobook's owned master.

  FFprobe must not run inside the short database transaction, so the master
  resolution and the probe run in a `before_transaction` hook. The validation
  reads the master itself: the probed duration and the embedded chapters are
  never ordinary input.

  The position is markable when the audiobook exists and is ready, when its
  owned master can be resolved and probed, when the master carries no
  embedded chapters and when the position is inside the probed duration. The
  beginning of the book is a valid start; a start at the very end of the
  audio or beyond it is refused.
  """

  use Ash.Resource.Change

  alias Ash.Error.Changes.InvalidArgument
  alias Ash.Error.Changes.InvalidAttribute
  alias SoundShelf.Audio
  alias SoundShelf.Library

  @impl Ash.Resource.Change
  def change(changeset, _opts, _context) do
    changeset
    |> cast_audiobook_id()
    |> Ash.Changeset.before_transaction(fn changeset ->
      case validate_position(changeset) do
        :ok -> changeset
        {:error, error} -> Ash.Changeset.add_error(changeset, error)
      end
    end)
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
        with {:ok, path} <- master(audiobook_id, storage_root(changeset)),
             {:ok, media} <- probe(path),
             :ok <- no_embedded_chapters(media) do
          within_duration(changeset, media)
        end
    end
  end

  # The owned ready master, resolved by the library's own action. The
  # resolution reads the record's own state, so a processing or failed book
  # is refused before any file is probed.
  defp master(audiobook_id, storage_root) do
    private_arguments =
      if is_binary(storage_root), do: %{storage_root: storage_root}, else: %{}

    case Library.master_download(audiobook_id, private_arguments: private_arguments) do
      {:ok, %{outcome: :available, path: path}} when is_binary(path) -> {:ok, path}
      {:ok, %{outcome: :not_found}} -> {:error, refusal(:audiobook_id, :not_found)}
      {:ok, %{outcome: :not_ready}} -> {:error, refusal(:audiobook_id, :not_ready)}
      {:ok, %{outcome: :unavailable}} -> {:error, refusal(:audiobook_id, :master_unavailable)}
    end
  end

  defp probe(path) do
    case Audio.probe(path) do
      {:ok, media} -> {:ok, media}
      {:error, _reason} -> {:error, refusal(:audiobook_id, :invalid_media)}
    end
  end

  # The chapter helper exists for chapterless books. Embedded chapters are
  # also what a successful write looks like, so this refusal is what keeps a
  # saved book uneditable in this release.
  defp no_embedded_chapters(media) do
    case Map.get(media, :chapters) do
      [] -> :ok
      nil -> :ok
      _chapters -> {:error, refusal(:audiobook_id, :embedded_chapters)}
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

  defp refusal(:position_ms, code) do
    InvalidAttribute.exception(
      field: :position_ms,
      message: message(code),
      vars: [code: code]
    )
  end

  defp refusal(field, code) do
    InvalidArgument.exception(
      field: field,
      message: message(code),
      vars: [code: code]
    )
  end

  defp message(:not_found), do: "Audiobook not found"
  defp message(:not_ready), do: "Audiobook is not ready"
  defp message(:master_unavailable), do: "The master file is missing or unreadable"
  defp message(:invalid_media), do: "The master audio could not be validated"
  defp message(:embedded_chapters), do: "The master already has embedded chapters"
  defp message(:out_of_duration), do: "must be within the master's probed duration"
end
