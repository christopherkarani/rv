#!/bin/sh
# Puts a build that was made here (build.sh) into ~/.rv2, then has it set
# itself up. For trying a build: nobody signed it.
#   sh put-in.sh [folder with bin/rv and lib/rv-linux, else the one it is in]
#
# The build it takes the place of stays, as bin/rv.before and
# lib/rv-linux.before.
set -eu

fail() {
  printf '✕ %s\n  Nothing on this computer changed.\n' "$1" >&2
  exit 1
}

main() {
  from=${1:-$(cd "$(dirname "$0")" && pwd)}
  root=$HOME/.rv2
  [ -x "$from/bin/rv" ] && [ -f "$from/lib/rv-linux" ] || fail "There is no build in $from."
  version=$("$from/bin/rv" --version 2> /dev/null) || fail "That build does not run on this computer."

  # A box from before rv gave each its own file would get the new one while the
  # old rv waits outside.
  if ! ls "$root"/boxes/copies/*/rv-linux > /dev/null 2>&1 &&
    pgrep -f "$root/lib/msb" > /dev/null; then
    fail "A box is open. End its agent, so that its work comes home, and run this again."
  fi

  umask 077
  mkdir -p "$root/bin" "$root/lib"
  for file in lib/rv-linux bin/rv; do
    # In the same folder, so that it takes its place in one step. A program that
    # runs keeps the file it began with.
    cp "$from/$file" "$root/$file.new"
    [ ! -e "$root/$file" ] || ln -f "$root/$file" "$root/$file.before"
    mv -f "$root/$file.new" "$root/$file"
  done
  link=$HOME/.local/bin/rv2
  (umask 022 && mkdir -p "$HOME/.local/bin")
  [ -e "$link" ] || ln -sf "$root/bin/rv" "$link"
  printf '✓ %-12s %s\n\n' rv "$version"
  "$root/bin/rv" setup
}

main "$@"
