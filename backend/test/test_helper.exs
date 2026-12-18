# The configured test storage root lives under the git-ignored backend/tmp;
# the storage validator refuses a root whose ancestors do not exist, so a
# fresh worktree cannot create it itself. Provision the parent here.
test_tmp = Path.expand("../tmp", __DIR__)
File.mkdir_p!(test_tmp)
# mkdir_p inherits the ambient umask and the storage validator rejects a
# group-writable ancestor, so pin the permissions it requires.
File.chmod!(test_tmp, 0o700)

ExUnit.start()
Ecto.Adapters.SQL.Sandbox.mode(SoundShelf.Repo, :manual)
