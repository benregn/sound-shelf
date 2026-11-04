defmodule SoundShelf.Library.Audiobook.Actions.CleanupOutcome do
  @moduledoc """
  The outcome of a rejected-acceptance cleanup.

  A cleanup either removes the files (`:cleaned`), keeps them because a
  committed audiobook owns them (`:committed`), keeps them because the
  acceptance outcome could not be read (`:uncertain`), or is refused for a
  bounded reason (`:refused`).

  The outcome is safe to hand to trusted server code: it carries no path, no
  file name and no raw diagnostic.
  """

  use Ash.TypedStruct

  typed_struct do
    field :outcome, :atom,
      allow_nil?: false,
      constraints: [one_of: [:cleaned, :committed, :uncertain, :refused]]

    field :reason, :atom
  end

  @doc "Builds the outcome of one cleanup result."
  @spec from_result(:ok | {:error, atom()}) :: %__MODULE__{}
  def from_result(:ok), do: %__MODULE__{outcome: :cleaned}
  def from_result({:error, :committed}), do: %__MODULE__{outcome: :committed}
  def from_result({:error, :uncertain}), do: %__MODULE__{outcome: :uncertain}
  def from_result({:error, reason}), do: %__MODULE__{outcome: :refused, reason: reason}
end
