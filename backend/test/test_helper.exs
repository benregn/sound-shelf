# The configured test storage root lives under the git-ignored backend/tmp;
# the storage validator refuses a root whose ancestors do not exist, so a
# fresh worktree cannot create it itself. Provision the parent here.
test_tmp = Path.expand("../tmp", __DIR__)
File.mkdir_p!(test_tmp)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(SoundShelf.Repo, :manual)
