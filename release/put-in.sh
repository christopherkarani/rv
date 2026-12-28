#!/bin/sh
# Puts a build that was made here (build.sh) into ~/.rv, then has it set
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

# While rv was a program for trying out beside another one, it was rv2 and lived
# in ~/.rv2. What is there comes along: keys, servers, the log, copies for undo,
# and the homes of the boxes with their sign-ins.
carry() {
  old=$HOME/.rv2
  # The link that the last time left for agents that were open then.
  [ ! -L "$old" ] || rm "$old"
  [ -d "$old" ] || return 0
  for run in "$old"/box/copies/*; do
    [ ! -d "$run" ] || fail "The work of a box has not come home yet. Start its agent once more, end it, and run this again."
  done
  [ ! -e "$root" ] || mv "$root" "$root.before"
  mv "$old" "$root"
  # An agent that is open now goes on calling the old path until it starts anew.
  ln -s .rv "$old"
  for home in "$root"/box/home/*; do
    # A box can write in its home: nothing here follows a link of its making.
    if [ -d "$home/.rv2" ] && [ ! -L "$home/.rv2" ] && [ ! -e "$home/.rv" ] && [ ! -L "$home/.rv" ]; then
      mv "$home/.rv2" "$home/.rv"
    fi
  done
  # The image of the boxes names its parts by their full paths.
  for list in "$root"/box/cache/vmdk/*.vmdk; do
    [ ! -f "$list" ] || { sed "s|\"$old/|\"$root/|" "$list" > "$list.new" && mv -f "$list.new" "$list"; }
  done
  # Files of rv's own that have another name now. Setup writes the new ones.
  for hook in .grok/hooks/rv2.json .config/muse/rv2-hooks.json; do
    ! grep -q "/bin/rv' hook " "$HOME/$hook" 2> /dev/null || rm "$HOME/$hook"
  done
  [ ! -L "$HOME/.local/bin/rv2" ] || rm "$HOME/.local/bin/rv2"
  printf '✓ %-12s %s\n' Moved "from ~/.rv2 to ~/.rv, with everything in it"
}

main() {
  from=${1:-$(cd "$(dirname "$0")" && pwd)}
  root=$HOME/.rv
  [ -x "$from/bin/rv" ] && [ -f "$from/lib/rv-linux" ] || fail "There is no build in $from."
  version=$("$from/bin/rv" --version 2> /dev/null) || fail "That build does not run on this computer."

  if [ -e "$HOME/.local/bin/rvd" ] || [ -e "$HOME/.local/bin/rv-cli" ]; then
    fail "An older rv is on this computer. Take it off first with  rv uninstall"
  fi

  # A box from before rv gave each its own file would get the new one while the
  # old rv waits outside.
  if ! ls "$root"/box/copies/*/rv-linux > /dev/null 2>&1 &&
    pgrep -f "$root/lib/msb" > /dev/null || pgrep -f "$HOME/.rv2/lib/msb" > /dev/null; then
    fail "A box is open. End its agent, so that its work comes home, and run this again."
  fi

  umask 077
  carry
  mkdir -p "$root/bin" "$root/lib"
  for file in lib/rv-linux bin/rv; do
    # In the same folder, so that it takes its place in one step. A program that
    # runs keeps the file it began with.
    cp "$from/$file" "$root/$file.new"
    [ ! -e "$root/$file" ] || ln -f "$root/$file" "$root/$file.before"
    mv -f "$root/$file.new" "$root/$file"
  done
  link=$HOME/.local/bin/rv
  (umask 022 && mkdir -p "$HOME/.local/bin")
  [ -e "$link" ] || ln -sf "$root/bin/rv" "$link"
  printf '✓ %-12s %s\n\n' rv "$version"
  "$root/bin/rv" setup
}

main "$@"
