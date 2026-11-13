#!/usr/bin/env bash
# Bootstrap a fresh git worktree: devenv tools, extension deps, git hooks,
# backend deps/DB/assets. backend/deps is cloned from the main worktree;
# compiled artifacts are not shared across toolchains. Start `devenv up`
# in the target worktree before running this script.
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

if [[ ${DEVENV_ROOT:-} != "$target_root" ]]; then
    exec devenv shell bash "$target_root/scripts/worktree-setup.sh" "$source_root" "$target_root"
fi

copy_dir() {
    local rel="$1" src="$source_root/$1" dst="$target_root/$1"
    if [[ ! -d $src || -e $dst ]]; then return; fi
    mkdir -p "$(dirname "$dst")"
    cp -Rc "$src" "$dst" 2>/dev/null || cp -R "$src" "$dst"
    echo "copied $rel"
}

if [[ $source_root != "$target_root" ]]; then
    copy_dir backend/deps
fi

project-setup
