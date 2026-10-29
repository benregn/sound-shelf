defmodule SoundShelfWeb.AudiobookComponents do
  @moduledoc """
  Presentation shared by the library pages.

  The saved-state component reports what the persisted record says. Nothing
  here describes a worker's execution status: this application has no
  execution read contract yet, so recorded activity, progress and retry
  scheduling are deliberately not shown.
  """

  use Phoenix.Component

  @doc """
  Renders the state an audiobook has saved on the server.

  The label reflects the persisted record only. Processing says execution
  status is unavailable instead of describing recorded activity as current
  work, and no state offers file access or a follow-up action.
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

  defp label(:processing), do: "Processing (saved state)"
  defp label(:ready), do: "Ready (saved state)"
  defp label(:failed), do: "Failed (saved state)"

  defp note(:processing) do
    "Execution status is unavailable. This state does not mean a worker is running."
  end

  defp note(_saved), do: "File access and actions are not part of this view."
end
