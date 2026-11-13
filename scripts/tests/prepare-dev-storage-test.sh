#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd -P)
mkdir -p "$root/scratch"
tmp=$(mktemp -d "$root/scratch/storage-test.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
prepare="$root/scripts/prepare-dev-storage.sh"

export SOUND_SHELF_STORAGE_ROOT="$tmp/media"
export PLUG_TMPDIR="$tmp/uploads"
bash "$prepare"
[[ $(stat -c %a "$SOUND_SHELF_STORAGE_ROOT") == 700 ]]
[[ $(stat -c %a "$PLUG_TMPDIR") == 700 ]]
bash "$prepare" # Repeated setup preserves private directories.

mkdir -m 755 "$tmp/public"
if SOUND_SHELF_STORAGE_ROOT="$tmp/public" bash "$prepare"; then
    echo 'FAIL: accepted a public directory' >&2; exit 1
fi
[[ $(stat -c %a "$tmp/public") == 755 ]] # Never chmod existing data.

ln -s "$tmp/media" "$tmp/link"
if SOUND_SHELF_STORAGE_ROOT="$tmp/link" bash "$prepare"; then
    echo 'FAIL: accepted a symlink' >&2; exit 1
fi
if SOUND_SHELF_STORAGE_ROOT="$tmp/link/child" bash "$prepare"; then
    echo 'FAIL: accepted a symlink ancestor' >&2; exit 1
fi
[[ ! -e "$tmp/media/child" ]]
if SOUND_SHELF_STORAGE_ROOT=relative bash "$prepare"; then
    echo 'FAIL: accepted a relative path' >&2; exit 1
fi
printf 'Private development storage checks passed\n'
