#!/bin/sh
# What CHANGELOG.md says about a version: release/notes.sh 0.4.0
set -eu
notes=$(awk -v heading="## $1" '$0 == heading { on = 1; next } /^## / { on = 0 } on' \
  "$(dirname "$0")/../CHANGELOG.md")
[ -n "$(printf %s "$notes" | tr -d '[:space:]')" ] || { echo "notes: nothing about $1" >&2; exit 1; }
printf '%s\n' "$notes"
