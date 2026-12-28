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
is "rv guards 1 agent" "$said"
is "rv $version" "$(clean "$home/.local/bin/rv" --version)"
is "added by rv" "$(cat "$home/.zshrc")"
clean "$home/.local/bin/rv" doctor > /dev/null || { echo "try: rv doctor finds a fault" >&2; exit 1; }
ask() {
  printf '{"hook_event_name":"PreToolUse","session_id":"try","cwd":"%s","tool_name":"Bash","tool_input":{"command":"%s"}}' "$home" "$1" |
    clean "$home/.rv/bin/rv" hook claude
}
is '"deny"' "$(ask 'git reset --hard')"
[ -z "$(ask 'git status')" ] || { echo "try: rv stops git status" >&2; exit 1; }
if [ "${SIGNED:-}" = 1 ]; then
  # The anonymous counts: without a key in the build, rv would say that this
  # build sends nothing.
  grep -q '^posthog_key=phc_' "$home/install.sh" || { echo "try: install.sh has no key for its counts" >&2; exit 1; }
  is "RV_ANALYTICS is set" "$(clean "$home/.local/bin/rv" analytics)"
fi
if [ "$(uname -s)" = Darwin ] && [ "${SIGNED:-}" = 1 ]; then
  codesign --verify --strict "$home/.rv/bin/rv"
  source="source=Notarized Developer ID"
  [ "${WITHOUT_APPLE:-}" != 1 ] || source="otarized Developer ID" # Either.
  is "$source" \
    "$(spctl --assess --type open --context context:primary-signature -vv "$home/.rv/bin/rv" 2>&1)"
fi
echo "try: rv $version installs, answers and stops"
