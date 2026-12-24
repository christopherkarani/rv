#!/bin/sh
# Puts rv into ~/.rv2, then has it set itself up:
#   curl -fsSL <address of a release>/install.sh | sh
#   sh install.sh <folder with the files of a release>
#
# Nothing on this computer changes before the files are checked: SHA256SUMS
# must carry the signature of rv's release key, and the download must be what
# SHA256SUMS says.
set -eu

# pack.sh writes the address of the release here.
from=
# The key that Scripts/release-sign-sums.sh signs with.
release_ssh_allowed_signers="rv-release ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEMFYUW10a2NhO/jbObXtkUBeEVIEtZr41KYMiXExr8D"

say() { printf '%s %-12s %s\n' "$1" "$2" "$3"; }
fail() {
  say ✕ "$1" "$2" >&2
  echo "  Nothing on this computer changed." >&2
  exit 1
}

get() {
  case "$from" in
    https://*) curl --proto '=https' --tlsv1.2 -fsSL "$from/$1" -o "$new/$1" ;;
    *) cp "$from/$1" "$new/$1" ;;
  esac 2> /dev/null || fail Download "$1 did not come from $from"
}

sha256() {
  if [ -x /usr/bin/shasum ]; then /usr/bin/shasum -a 256 "$1"; else /usr/bin/sha256sum "$1"; fi |
    cut -d ' ' -f 1
}

main() {
  from=${1:-$from}
  [ -n "$from" ] || fail Download "this is not the install.sh of a release"

  case "$(uname -s) $(uname -m)" in
    "Darwin arm64") name=macos-arm64 ;;
    "Linux x86_64") name=linux-x86_64 ;;
    "Linux aarch64") name=linux-arm64 ;;
    *) fail Computer "rv runs on Macs with Apple Silicon and on Linux, not on $(uname -sm)" ;;
  esac
  # By its full path: one that comes earlier on the PATH must not decide.
  [ -x /usr/bin/ssh-keygen ] ||
    fail Signature "checking it takes ssh-keygen; install openssh-client first"

  echo "◆ rv install"
  root=$HOME/.rv2
  umask 077
  mkdir -p "$root/bin" "$root/lib"
  # In the same folder, so that each file takes its place in one step.
  new=$(mktemp -d "$root/.new-XXXXXX")
  trap 'rm -rf "$new"; rmdir "$root/bin" "$root/lib" "$root" 2> /dev/null || :' EXIT
  trap 'exit 130' INT TERM

  package=rv-$name.tar.gz
  get SHA256SUMS
  get SHA256SUMS.sig
  printf '%s\n' "$release_ssh_allowed_signers" > "$new/signers"
  /usr/bin/ssh-keygen -Y verify -f "$new/signers" -I rv-release -n rv-release \
    -s "$new/SHA256SUMS.sig" < "$new/SHA256SUMS" > /dev/null 2>&1 ||
    fail Signature "SHA256SUMS was not signed by rv's release key"
  wanted=$(sed -n "s/^\([0-9a-f]\{64\}\)  $package\$/\1/p" "$new/SHA256SUMS")
  [ -n "$wanted" ] || fail Download "this release has nothing for $name"
  get "$package"
  [ "$(sha256 "$new/$package")" = "$wanted" ] ||
    fail Download "$package is not the file that rv's release key signed"

  tar -xzf "$new/$package" -C "$new" bin/rv lib/rv-linux ||
    fail Download "$package cannot be unpacked"
  version=$("$new/bin/rv" --version 2> /dev/null) || fail rv "it does not run on this computer"
  mv -f "$new/lib/rv-linux" "$root/lib/rv-linux"
  mv -f "$new/bin/rv" "$root/bin/rv"
  say ✓ rv "$version · its files are signed"

  link=$HOME/.local/bin/rv2
  (umask 022 && mkdir -p "$HOME/.local/bin")
  if [ -L "$link" ] || [ ! -e "$link" ]; then
    ln -sf "$root/bin/rv" "$link"
  else
    say ◐ Command "another program called rv2 is in ~/.local/bin · it stays; rv is ~/.rv2/bin/rv"
  fi
  case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *) say ◐ Command "rv2 is found once ~/.local/bin is on your PATH" ;;
  esac
  echo
  "$root/bin/rv" setup
}

# On the last line: half a download does nothing.
main "$@"
