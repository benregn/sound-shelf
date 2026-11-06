ExUnit.start()
{:ok, _catalogue} = SoundShelf.FixtureCatalogue.start_link()
Ecto.Adapters.SQL.Sandbox.mode(SoundShelf.Repo, :manual)
