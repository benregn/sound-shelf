defmodule SoundShelf.Yoto.AppendStatus do
  @moduledoc """
  Read-side presentation facts of one append row.

  Two facts decide what a row's status line may honestly say, and neither
  is stored on the row:

  - Whether the queue still owns the row's job. An `appending` row without
    one can never settle itself — its write outcome is uncertain, however
    young it looks, and the sweep will confirm that within minutes.
  - Whether another append holds the same target. A `pending` row behind
    such a hold is not being added: it is waiting, possibly until an
    operator resolves the row that holds the target.

  Both are recomputed on every read: they are observations of the present,
  never frozen facts.
  """

  alias SoundShelf.Yoto.Append
  alias SoundShelf.Yoto.Append.ActiveJob

  require Ash.Query

  @doc """
  The presentation facts of one append row: `%{job_active:, target_held:}`.
  """
  @spec facts(Append.t()) :: %{job_active: boolean(), target_held: boolean()}
  def facts(%Append{} = append) do
    %{
      job_active: job_active?(append),
      target_held: target_held?(append)
    }
  end

  defp job_active?(append) do
    append.status in [:pending, :appending] and ActiveJob.active?(append.id)
  end

  defp target_held?(%Append{status: :pending} = append) do
    Append
    |> Ash.Query.filter(
      playlist_id == ^append.playlist_id and status in [:appending, :unconfirmed] and
        id != ^append.id
    )
    |> Ash.exists?()
  end

  defp target_held?(_append), do: false
end
