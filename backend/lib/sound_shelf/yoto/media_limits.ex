defmodule SoundShelf.Yoto.MediaLimits do
  @moduledoc """
  The source-media limits shared by Yoto delivery and append.

  The source-duration rule is one policy: acceptance and the worker's
  exact stable-view recheck must never drift apart.
  """

  @doc """
  Validates the duration of one probed source medium.

  The duration must be a positive number. There is no upper bound: the
  owner's first-party website test showed over-hour audio under the byte
  ceiling working there, so a missing or invalid duration is the only
  duration refusal.
  """
  @spec source_duration(term()) :: :ok | {:error, :unknown_duration}
  def source_duration(media) when is_map(media) do
    case Map.get(media, :duration) do
      duration when is_number(duration) and duration > 0 ->
        :ok

      _unknown_or_invalid ->
        {:error, :unknown_duration}
    end
  end

  def source_duration(_media), do: {:error, :unknown_duration}
end
