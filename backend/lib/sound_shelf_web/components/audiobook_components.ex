defmodule SoundShelfWeb.AudiobookComponents do
  @moduledoc """
  Presentation shared by the library pages.

  Two components report the state of an audiobook, and they are kept apart.

  `saved_state/1` reports what the persisted record says. It is used by the
  library list, which shows the saved records of the library and nothing
  else.

  `live_status/1` reports what the import of an audiobook is really doing.
  It is used by the detail page, which reads the execution status of the
  domain and shows what the queue owns: a queued import, a running import
  with its stage, a waiting retry, an import that needs a person, and the
  two terminal states.

  The live status never describes a stage it cannot prove. An import that
  runs without a known stage is reported as running, and an upload never
  reports an acquisition stage it does not have.
  """

  use Phoenix.Component

  @doc """
  Renders the state an audiobook has saved on the server.

  The label reflects the persisted record only. The note points at the
  audiobook's own page, where the live status, the download and the retry
  are.
  """
  attr :state, :atom, required: true, doc: "the audiobook's saved lifecycle state"

  def saved_state(assigns) do
    ~H"""
    <div class="text-sm text-base-content/70">
      <p class="font-medium">{label(@state)}</p>
      <p>{note(@state)}</p>
    </div>
    """
  end

  @doc """
  Renders the live status of an audiobook's import.

  The status is the one the domain read: the state of the record, the
  activity of a running import and the state of the job the queue owns.
  Nothing is inferred here, and no progress and no remaining time is
  claimed.
  """
  attr :status, :atom, required: true, doc: "the execution status of the import"
  attr :activity, :atom, default: nil, doc: "the activity of a running import"

  def live_status(assigns) do
    ~H"""
    <div class="text-sm text-base-content/70">
      <p class="font-medium">{live_label(@status, @activity)}</p>
      <p>{live_note(@status, @activity)}</p>
    </div>
    """
  end

  defp label(:processing), do: "Processing"
  defp label(:ready), do: "Ready"
  defp label(:failed), do: "Failed"

  defp note(:processing), do: "Open the audiobook to see whether an import runs."
  defp note(:ready), do: "Open the audiobook for its download."
  defp note(:failed), do: "Open the audiobook for its retry."

  # The live labels name what the import is doing, never a stage that the
  # status does not prove.
  defp live_label(:ready, _activity), do: "Ready"
  defp live_label(:failed, _activity), do: "Failed"
  defp live_label(:queued, _activity), do: "Queued"
  defp live_label(:running, :preparing), do: "Preparing"
  defp live_label(:running, :verifying), do: "Verifying"
  defp live_label(:running, _activity), do: "Working"
  defp live_label(:retry_wait, _activity), do: "Waiting to retry"
  defp live_label(:not_running, _activity), do: "Needs attention"

  # The notes say what the status means. No percentage and no remaining
  # time is promised.
  defp live_note(:ready, _activity), do: "The audio is prepared and can be downloaded."
  defp live_note(:failed, _activity), do: "The import did not finish."
  defp live_note(:queued, _activity), do: "The import is waiting for the worker to pick it up."
  defp live_note(:running, :preparing), do: "The audio is being prepared."
  defp live_note(:running, :verifying), do: "The prepared audio is being verified."
  defp live_note(:running, _activity), do: "The import is running."
  defp live_note(:retry_wait, _activity), do: "The import will try again on its own."
  defp live_note(:not_running, _activity), do: "The import is not running. It needs a person."
end
