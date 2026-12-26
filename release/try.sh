#!/bin/bash
# Installs a packed release into a home folder that goes away again, the way
# a person does, and asks what came of it:
#   release/try.sh [folder with the assets, or the address of a release]
set -euo pipefail
from=${1:-$(cd "$(dirname "$0")" && pwd)/out/assets}
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
mkdir "$home/.claude"
is() { case "$2" in *"$1"*) ;; *) printf 'try: expected: %s\n%s\n' "$1" "$2" >&2; exit 1 ;; esac; }
clean() { env -i HOME="$home" PATH=/usr/bin:/bin:/usr/sbin:/sbin SHELL=/bin/zsh RV_ANALYTICS=0 "$@" 2>&1; }

case "$from" in
  https://*) curl --proto '=https' -fsSL "$from/install.sh" -o "$home/install.sh" ;;
  *) cp "$from/install.sh" "$home/install.sh" ;;
esac
version=$(sed -n 's/^version=//p' "$home/install.sh")
# From an address it gets its files by itself.
case "$from" in
  https://*) said=$(clean sh "$home/install.sh") ;;
  *) said=$(clean sh "$home/install.sh" "$from") ;;
esac || { echo "$said"; exit 1; }
echo "$said"
is "$version · signed by rv's release key" "$said"
is "rv is guarding Claude" "$said"
is "rv2 $version" "$(clean "$home/.local/bin/rv2" --version)"
is "added by rv" "$(cat "$home/.zshrc")"
clean "$home/.local/bin/rv2" doctor > /dev/null || { echo "try: rv2 doctor finds a fault" >&2; exit 1; }
ask() {
  printf '{"hook_event_name":"PreToolUse","session_id":"try","cwd":"%s","tool_name":"Bash","tool_input":{"command":"%s"}}' "$home" "$1" |
    clean "$home/.rv2/bin/rv" hook claude
}
is '"deny"' "$(ask 'git reset --hard')"
[ -z "$(ask 'git status')" ] || { echo "try: rv stops git status" >&2; exit 1; }
if [ "$(uname -s)" = Darwin ] && [ "${SIGNED:-}" = 1 ]; then
  codesign --verify --strict "$home/.rv2/bin/rv"
  is "source=Notarized Developer ID" \
    "$(spctl --assess --type open --context context:primary-signature -vv "$home/.rv2/bin/rv" 2>&1)"
fi
echo "try: rv $version installs, answers and stops"
