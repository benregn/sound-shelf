defmodule SoundShelf.Library.Audiobook.Validations.MustBeProcessing do
  @moduledoc """
  Requires the stored audiobook to still be processing.

  The condition is checked by the database against the stored row, so a stale
  worker cannot record activity on an audiobook that already finished or
  failed.
  """

  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidAttribute

  @impl Ash.Resource.Validation
  def atomic(_changeset, _opts, _context) do
    {:atomic, [], expr(^ref(:state) != :processing),
     expr(
       error(^InvalidAttribute, %{
         field: :state,
         message: "must be processing"
       })
     )}
  end
end
