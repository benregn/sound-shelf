defmodule SoundShelf.Yoto.MediaLimits do
  @moduledoc """
  The source-media limits shared by Yoto delivery and append.

  The strict source-duration rule is one policy: acceptance and the worker's
  exact stable-view recheck must never drift apart.
  """

  @max_duration_seconds 3_600

  @doc """
  Validates the duration of one probed source medium.

  The duration must be finite, positive and strictly under one hour. Exactly
  one hour is too long; a missing or invalid duration is unknown.
  """
  @spec source_duration(term()) :: :ok | {:error, :too_long | :unknown_duration}
  def source_duration(media) when is_map(media) do
    case Map.get(media, :duration) do
      duration when is_number(duration) and duration > 0 and duration < @max_duration_seconds ->
        :ok

      duration when is_number(duration) and duration >= @max_duration_seconds ->
        {:error, :too_long}

      _unknown_or_invalid ->
        {:error, :unknown_duration}
    end
  end

  def source_duration(_media), do: {:error, :unknown_duration}
end
