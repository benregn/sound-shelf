defmodule SoundShelf.Repo.Migrations.AddOban do
  @moduledoc """
  Creates the Oban job tables on the application repo.

  The migration uses the installed Oban version's own forward migration, so the schema matches
  the Oban release that is locked in `mix.lock`.
  """

  use Ecto.Migration

  def up, do: Oban.Migration.up()

  def down, do: Oban.Migration.down()
end
