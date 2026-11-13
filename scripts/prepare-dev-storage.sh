#!/usr/bin/env bash
# Requires GNU coreutils from devenv. Never repair permissions on existing data.
set -euo pipefail
umask 077
# Keep these defaults development-only; tests retain their own storage roots.
export SOUND_SHELF_STORAGE_ROOT=${SOUND_SHELF_STORAGE_ROOT:-${SOUND_SHELF_DEV_STORAGE_ROOT:?}}
export PLUG_TMPDIR=${PLUG_TMPDIR:-${SOUND_SHELF_DEV_UPLOAD_ROOT:?}}
for variable in SOUND_SHELF_STORAGE_ROOT PLUG_TMPDIR; do
    directory=${!variable:?"$variable must be set"}
    if [[ $directory != /* || $(realpath -m -- "$directory") != "$directory" ]]; then
        echo "error: $variable must be an absolute, canonical path without symlinks" >&2
        exit 1
    fi
    mkdir -p -- "$directory"
    if [[ ! -d $directory || -L $directory ||
          $(stat -c %u -- "$directory") != "$(id -u)" ||
          $(stat -c %a -- "$directory") != 700 ]]; then
        echo "error: $variable must be a private (0700) directory owned by this user" >&2
        exit 1
    fi
done
