# SoundShelf devbox

## Workspace and tools

The exe.dev checkout lives at `/home/exedev/workspace/sound-shelf`. The
workspace and home directory persist on the VM; persistence is not a backup.
Use GitHub for source backups and back up private media/database data separately.
`cwork` is an interactive Bash alias for entering the checkout.

Mise manages the exact Node, pnpm, Erlang, Elixir, FFmpeg and PostgreSQL
versions in `mise.toml` (`mise install` installs their binaries).
It is activated in interactive Bash and its shims are on the login-shell PATH.
For scripts, use `mise exec -- COMMAND`.

The VM also has Python 3 with venv/pipx/uv, Go, Git, GitHub CLI, GCC/Make,
pkg-config, SQLite, jq, ripgrep, fd (`fdfind` on Ubuntu), fzf, tmux,
ShellCheck, FFmpeg/FFprobe, and inotify-tools. Docker is preinstalled.
Use Python virtual environments instead of installing into system Python.

The repository pins FFmpeg and FFprobe 8.1.1 through mise. Use
`mise exec -- ffmpeg -version` to verify the active version and
`mise exec -- ffmpeg -h filter=loudnorm` to check for `stats_file`, which the
backend needs. The older manually built `/opt/ffmpeg` binaries and
`/usr/local/bin` symlinks may still exist on this VM but are not the pinned
repository toolchain; plain commands outside mise can select them. Ubuntu
24.04's packaged FFmpeg 6.1 lacks the required option.

## GitHub integration

The checkout's `origin` uses the `benregn-sound-shelf` integration:

```sh
git remote -v
# https://github.int.exe.xyz/benregn/sound-shelf.git
git fetch origin
git switch -c my-change
git push -u origin HEAD
```

Authentication is injected by the VM integration, not stored in the checkout.
Do not replace the remote with a token-bearing URL. The `gh` CLI does not
automatically inherit Git transport authentication; do not assume it is logged in.
Commits use the repository-local `SoundShelf Devbox` identity and the VM
owner's email. Change the local Git identity if desired.

## Local database

Ubuntu PostgreSQL runs as a boot-enabled systemd service. Development and
tests use the repository defaults: loopback port 5432, role `postgres`,
password `postgres`, databases `sound_shelf_dev` and `sound_shelf_test`.
These are local development credentials, not production credentials. Do not
expose PostgreSQL through the VM proxy or widen its loopback listener.
Mise supplies PostgreSQL binaries but does not manage this existing service,
replace its server executable, or initialize its data. Do not start a second
cluster on the same port. For a fresh machine without a running server, see
the optional local cluster instructions in `backend/README.md`.

```sh
sudo systemctl status postgresql
pg_isready -h localhost
```

PostgreSQL keeps data under `/var/lib/postgresql`. `mix setup` initializes
the development database; `mix test` initializes the separate test database.
Do not run reset/drop tasks unless intentionally discarding local data.

## Backend

From `backend/`:

```sh
mise exec -- mix setup
mise exec -- mix compile --warnings-as-errors
mise exec -- mix assets.build
mise exec -- mix ci
```

The boot-enabled `sound-shelf-dev.service` runs `mix phx.server` on loopback
port 8000, reachable through the authenticated exe.dev HTTPS proxy at
`https://level-galette.exe.xyz/`. This is a development server, including dev
tools, not a hardened production deployment; do not share it publicly.

```sh
sudo systemctl status sound-shelf-dev
sudo systemctl restart sound-shelf-dev
journalctl -u sound-shelf-dev -n 100 --no-pager
sudo systemctl stop sound-shelf-dev
```

The unit is `/etc/systemd/system/sound-shelf-dev.service`; its environment
file is `/home/exedev/.config/devbox/sound-shelf.env`.
It uses the unprivileged `exedev` user and waits for PostgreSQL.
Private media and upload temporary files are outside the checkout:

- `/home/exedev/workspace/.data/sound-shelf/library`
- `/home/exedev/workspace/.data/sound-shelf/uploads`

These directories are mode `0700`. The service alone loads the storage
environment; it is deliberately not exported in shell profiles, so tests
keep their isolated storage roots. To work interactively, stop the service
first, then run:

```sh
set -a
. /home/exedev/.config/devbox/sound-shelf.env
set +a
mise exec -- iex -S mix phx.server
```

Use a separate shell without that environment when running tests.
The service does not run migrations on every boot; after pulling migrations,
stop it, run `mix ash.setup` from `backend/`, then restart it.

## Extension

From `extension/`:

```sh
mise exec -- pnpm install --frozen-lockfile
mise exec -- pnpm exec lefthook install
mise exec -- pnpm check
mise exec -- pnpm exec vitest run
mise exec -- pnpm build
```

Load `extension/.output/chrome-mv3` unpacked in a dedicated Chrome profile.
For submission to this devbox, build with an explicit origin:

```sh
WXT_SOUND_SHELF_BACKEND_ORIGIN=https://level-galette.exe.xyz mise exec -- pnpm build
```

The exe.dev proxy requires the browser's authenticated VM session; verify that
session before testing submission. Do not change extraction safeguards or
use unauthorized source sessions when testing. See the component READMEs for
the complete workflows.
