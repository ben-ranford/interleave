#!/bin/sh
set -eu

if [ "$#" -gt 1 ]; then
    printf '%s\n' 'Usage: build-notarization-payload.sh [output-directory]' >&2
    exit 1
fi

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
output=${1:-"$root/dist"}
mkdir -p "$output"
export INTERLEAVE_MAC_OUTPUT_DIR
INTERLEAVE_MAC_OUTPUT_DIR=$(CDPATH= cd -- "$output" && pwd)
export INTERLEAVE_MAC_UNIVERSAL=1
unset INTERLEAVE_MAC_CASK_PYTHON INTERLEAVE_MAC_HOMEBREW
exec /bin/sh "$root/scripts/build-mac-app.sh"
