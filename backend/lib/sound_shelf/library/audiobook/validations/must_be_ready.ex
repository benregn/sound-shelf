defmodule SoundShelf.Library.Audiobook.Validations.MustBeReady do
  @moduledoc """
  Requires the stored audiobook to still be ready.

  The condition is checked by the database against the stored row, so a stale
  caller cannot clear the source reference of an audiobook that is still
  processing or has already failed.
  """

  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl Ash.Resource.Validation
  def atomic(_changeset, _opts, _context) do
    {:atomic, [], expr(^ref(:state) != :ready),
     expr(
       error(^InvalidAttribute, %{
         field: :state,
         message: "must be ready"
       })
     )}
  end
end
