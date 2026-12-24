#!/bin/bash
# Signs the Mac rv and has Apple notarise it, on a Mac, after build.sh:
#   rust/release/sign-macos.sh [--dry-run]
#
# It needs, under the names Scripts/sign-macos.sh uses too:
#   DEVELOPER_ID_APP   "Developer ID Application: NAME (TEAM)", in the keychain
#   NOTARY_KEY_ID, NOTARY_ISSUER_ID   of an App Store Connect API key
#   NOTARY_KEY_PATH    that key's .p8 file
# --dry-run prints the commands, needs none of these and runs anywhere.
set -euo pipefail
cd "$(dirname "$0")/out"

run() { "$@"; }
if [ "${1:-}" = --dry-run ]; then
  run() { printf '%q ' "$@"; echo; }
  : "${DEVELOPER_ID_APP:=<DEVELOPER_ID_APP>}" "${NOTARY_KEY_ID:=<NOTARY_KEY_ID>}"
  : "${NOTARY_ISSUER_ID:=<NOTARY_ISSUER_ID>}" "${NOTARY_KEY_PATH:=<NOTARY_KEY_PATH>}"
fi
: "${DEVELOPER_ID_APP:?}" "${NOTARY_KEY_ID:?}" "${NOTARY_ISSUER_ID:?}" "${NOTARY_KEY_PATH:?}"

rv=macos-arm64/bin/rv
[ -f "$rv" ] || { echo "sign: $rv is missing; run build.sh first" >&2; exit 1; }

# The identifier stays when the command gets another name: the keychain knows
# by it which program may read the keys.
run codesign --force --options runtime --timestamp \
  --identifier dev.rv.program --sign "$DEVELOPER_ID_APP" "$rv"
run codesign --verify --strict "$rv"

# A bare program cannot carry Apple's ticket. macOS asks for it online.
upload=$(mktemp -d)
trap 'rm -rf "$upload"' EXIT
run ditto -c -k "$rv" "$upload/rv.zip"
run xcrun notarytool submit "$upload/rv.zip" --wait --timeout 30m \
  --key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID"
run spctl --assess --type open --context context:primary-signature -vv "$rv"
