#!/bin/bash
# Signs the Mac rv and has Apple notarise it, on a Mac, after build.sh:
#   release/sign-macos.sh [--dry-run]
#
# It needs:
#   DEVELOPER_ID_APP   "Developer ID Application: NAME (TEAM)", in the keychain
#   NOTARY_KEY_ID, NOTARY_ISSUER_ID   of an App Store Connect API key
#   NOTARY_KEY_PATH    that key's .p8 file
# On a computer without the certificate, such as GitHub's, also:
#   MACOS_CERT_P12, MACOS_CERT_PASSWORD   the certificate with its key, in
#                      base64, and its password. They go into a keychain that
#                      is deleted at the end
# WITHOUT_APPLE=1 goes on when Apple refuses the account, never when it refuses
# the program.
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

work=$(mktemp -d)
keychain=
had=()
clean() {
  if [ -n "$keychain" ]; then
    security list-keychains -d user -s "${had[@]}"
    security delete-keychain "$keychain"
  fi
  rm -rf "$work"
}
trap clean EXIT

if [ -n "${MACOS_CERT_P12:-}" ]; then
  password=$(openssl rand -hex 24)
  while IFS= read -r one; do had+=("$(echo "$one" | tr -d ' "')"); done < <(security list-keychains -d user)
  security create-keychain -p "$password" "$work/rv.keychain-db"
  keychain=$work/rv.keychain-db
  security set-keychain-settings -lut 3600 "$keychain"
  security unlock-keychain -p "$password" "$keychain"
  (umask 077 && printf %s "$MACOS_CERT_P12" | base64 --decode > "$work/cert.p12")
  security import "$work/cert.p12" -k "$keychain" -P "$MACOS_CERT_PASSWORD" -T /usr/bin/codesign
  security import ../certs/DeveloperIDG2CA.cer -k "$keychain" # The one that vouches for it.
  security set-key-partition-list -S apple-tool:,apple: -s -k "$password" "$keychain" > /dev/null
  security list-keychains -d user -s "$keychain" "${had[@]}"
fi

# The identifier stays when the command gets another name: the keychain knows
# by it which program may read the keys.
run codesign --force --options runtime --timestamp \
  --identifier dev.rv.program --sign "$DEVELOPER_ID_APP" "$rv"
run codesign --verify --strict "$rv"

# A bare program cannot carry Apple's ticket. macOS asks for it online.
run ditto -c -k "$rv" "$work/rv.zip"
apple=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
run xcrun notarytool submit "$work/rv.zip" --wait --timeout 30m "${apple[@]}" 2>&1 | tee "$work/answer" || :
if [ "${1:-}" != --dry-run ] && ! grep -q 'status: Accepted' "$work/answer"; then
  echo "sign: Apple did not notarise rv" >&2
  submission=$(awk '$1 == "id:" { print $2; exit }' "$work/answer")
  if [ -n "$submission" ]; then
    xcrun notarytool log "$submission" "${apple[@]}" >> "$work/answer" || :
    cat "$work/answer" >&2
  fi
  # Both are about the account and say nothing of rv: it may not have anything
  # notarised (7000), or its holder has not accepted Apple's newest agreement.
  # The same file can be sent again later, and then counts as notarised.
  [ "${WITHOUT_APPLE:-}" = 1 ] &&
    grep -qE '"statusCode": 7000,|A required agreement is missing or has expired' "$work/answer" || exit 1
  echo "sign: rv is signed, but not notarised" >&2
  exit 0
fi
run spctl --assess --type open --context context:primary-signature -vv "$rv"
