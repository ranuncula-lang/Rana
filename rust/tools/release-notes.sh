#!/bin/sh
# Prints the notes of a version: its section of CHANGELOG.md, without the heading.
# usage: release-notes.sh VERSION
set -eu
notes=$(awk -v heading="### $1" '$0 == heading { on = 1; next } /^##+ / && !/^####/ { on = 0 } on' "$(dirname "$0")/../../CHANGELOG.md")
[ -n "$notes" ] || { echo "release-notes.sh: CHANGELOG.md has nothing about $1" >&2; exit 1; }
echo "$notes"
