#!/usr/bin/env bash
# Bootstrap a fresh git worktree: mise tools, extension deps, git hooks,
# backend deps/DB/assets. backend/deps and backend/_build are cloned from the
# main worktree to warm the first compile; Postgres must be running.
#
# Usage:
#   scripts/worktree-setup.sh                      # run inside the worktree
#   scripts/worktree-setup.sh SOURCE_ROOT TARGET_ROOT   # run from anywhere
set -euo pipefail

if [[ $# -eq 2 ]]; then
    source_root=$(cd "$1" && pwd -P)
    target_root=$(cd "$2" && pwd -P)
    if [[ $(git -C "$source_root" rev-parse --path-format=absolute --git-common-dir) != \
          $(git -C "$target_root" rev-parse --path-format=absolute --git-common-dir) ]]; then
        echo "error: $source_root and $target_root are not worktrees of the same repository" >&2
        exit 65
    fi
elif [[ $# -eq 0 ]]; then
    cd "$(dirname "$0")/.."
    target_root=$(pwd -P)
    source_root=$(dirname "$(git rev-parse --path-format=absolute --git-common-dir)")
else
    echo "usage: $0 [SOURCE_ROOT TARGET_ROOT]" >&2
    exit 64
fi

cd "$target_root"

copy_dir() {
    local rel="$1" src="$source_root/$1" dst="$target_root/$1"
    if [[ ! -d $src || -e $dst ]]; then return; fi
    mkdir -p "$(dirname "$dst")"
    cp -Rc "$src" "$dst" 2>/dev/null || cp -R "$src" "$dst"
    echo "copied $rel"
}

if [[ $source_root != "$target_root" ]]; then
    copy_dir backend/deps
    copy_dir backend/_build
fi

mise trust
mise install

(
    pnpm --dir extension install
    pnpm --dir extension exec lefthook install
) &
extension_pid=$!

(cd backend && mix setup) &
backend_pid=$!

status=0
wait "$extension_pid" || { echo "extension setup failed" >&2; status=1; }
wait "$backend_pid" || { echo "backend setup failed" >&2; status=1; }
exit "$status"
