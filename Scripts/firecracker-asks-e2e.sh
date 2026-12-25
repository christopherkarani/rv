#!/usr/bin/env bash
# Answer what a box asks, with a provider on localhost that rv trusts.
#
#   Scripts/firecracker-asks-e2e.sh --bin DIR --built DIR [--only WORDS]
#
# Makes a throwaway CA and a certificate for localhost, and runs
# firecracker-asks-proof.py, which says what DIR holds, in a private mount
# namespace where the system CA bundle has that CA too. rv's gateway reaches
# a provider with the system bundle and nothing else, so this is how one on
# localhost is trusted without touching the host's trust store.
#
# Needs root for the mount: sudo is asked when this isn't root. The proof runs
# as the account that started this. Exit status is the proof's.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BUNDLE=/etc/ssl/certs/ca-certificates.crt

die() { printf 'firecracker-asks-e2e: %s\n' "$1" >&2; exit 2; }

[[ "$(uname -s)" == Linux ]] || die "needs a Linux host"
[[ -f "$BUNDLE" ]] || die "$BUNDLE is missing (package ca-certificates)"
for tool in openssl python3 unshare setpriv; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool"
done
root=()
if [[ "$(id -u)" != 0 ]]; then
  sudo -n true 2>/dev/null || die "needs root for a mount namespace, and sudo asks for a password"
  root=(sudo -n)
fi

STAGE="$(mktemp -d /var/tmp/rv-asks-e2e.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT
(
  cd "$STAGE"
  openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.pem -days 2 -subj "/CN=rv asks e2e CA" 2>/dev/null
  openssl req -newkey rsa:2048 -nodes -keyout server.key -out server.csr -subj "/CN=localhost" 2>/dev/null
  printf 'subjectAltName=DNS:localhost\n' > san.cnf
  openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -CAcreateserial -out server.pem -days 2 \
    -extfile san.cnf 2>/dev/null
  # The CA's key signs nothing else.
  rm -f ca.key ca.srl server.csr san.cnf
  cat "$BUNDLE" ca.pem > bundle.crt
)
chmod 0644 "$STAGE/bundle.crt"

# shellcheck disable=SC2016 # the inner shell expands these
"${root[@]}" unshare --mount --propagation private -- sh -c '
  mount --bind "$1/bundle.crt" "$2" && uid="$3" gid="$4" && shift 4 &&
  exec setpriv --reuid "$uid" --regid "$gid" --init-groups "$@"' sh \
  "$STAGE" "$BUNDLE" "$(id -u)" "$(id -g)" \
  env -u HTTPS_PROXY -u https_proxy HOME="$HOME" PATH="$PATH" RV_PROOF_CERTIFICATES="$STAGE" \
  python3 "$HERE/firecracker-asks-proof.py" "$@"
