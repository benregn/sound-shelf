defmodule SoundShelf.Library.Audiobook.Changes.SetAttributeFromArgument do
  @moduledoc """
  Copies a private action argument into an attribute.

  Trusted internal callers supply values such as the published master path as
  private action arguments. The value is copied as a literal, so the attribute
  keeps its own type constraints and the update stays atomic.
  """

  use Ash.Resource.Change

  @impl true
  def change(changeset, opts, _context) do
    case Ash.Changeset.fetch_argument(changeset, opts[:argument]) do
      {:ok, value} -> Ash.Changeset.change_attribute(changeset, opts[:attribute], value)
      :error -> changeset
    end
  end

  @impl true
  def atomic(changeset, opts, _context) do
    case Ash.Changeset.fetch_argument(changeset, opts[:argument]) do
      {:ok, value} -> {:atomic, %{opts[:attribute] => value}}
      :error -> :ok
    end
  end
end
