#!/usr/bin/env bash
# Scripts/linux-rv-run-e2e.sh — `rv run` on Linux with a real HTTPS
# request, end to end (docs/security/secrets-gateway-policy.md,
# "Uncontained launches").
#
# As root: makes a throwaway CA and a certificate for localhost, a
# throwaway account, and runs Scripts/linux-rv-run-e2e.py as that account
# inside a private mount namespace where the system CA bundle is the
# system's plus the throwaway CA. rv's gateway reaches its upstream with
# the system bundle and nothing else, so this is how a test upstream on
# localhost is trusted without touching the host's trust store. Everything
# it made is removed at the end.
#
# Then Scripts/linux-platform-key-e2e.py the same way, for a key the cloud
# platform adds: in a network namespace of its own, so that the requests
# it makes in the name of a real API can reach nothing real.
#
#   Scripts/linux-rv-run-e2e.sh [BUILD-DIRECTORY]   (default .build/debug)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$(cd "${1:-$ROOT/.build/debug}" && pwd)"
OWNER="rv-e2e-run"
BUNDLE=/etc/ssl/certs/ca-certificates.crt

log() { printf 'rv-run-e2e: %s\n' "$*" >&2; }
die() { log "$*"; exit 1; }

[[ "$(uname -s)" == "Linux" ]] || die "Linux only"
[[ "$(id -u)" == "0" ]] || die "needs root (a mount namespace and a throwaway account)"
for binary in rv rv-isolation-exec; do
  [[ -x "$BUILD/$binary" ]] || die "$BUILD/$binary is not built (swift build)"
done
getent passwd "$OWNER" >/dev/null && die "the account $OWNER already exists; not touching it"

STAGE="$(mktemp -d /var/tmp/rv-run-e2e.XXXXXX)"
cleanup() {
  local status=$?
  set +e
  pkill -KILL -u "$OWNER" 2>/dev/null
  userdel --remove "$OWNER" >/dev/null 2>&1
  rm -rf "$STAGE"
  exit "$status"
}
trap cleanup EXIT

# rv and its launcher where any account can run them, as an install has
# them, and the driver with them: a checkout is often under a home the
# throwaway account cannot enter.
install -m 0755 "$BUILD/rv" "$BUILD/rv-isolation-exec" "$STAGE/"
# The Swift runtime beside rv, as a release has it: a build finds it in
# its toolchain's directory, which is often under a home too. rv looks
# beside itself when that directory cannot be read.
ldd "$BUILD/rv" | awk '$2 == "=>" && $3 ~ /^\// { print $3 }' | while read -r library; do
  case "$library" in
    */swift/*) install -m 0755 "$(readlink -f "$library")" "$STAGE/$(basename "$library")" ;;
    /lib/*|/lib64/*|/usr/lib/*|/usr/lib64/*) ;;
    *) install -m 0755 "$(readlink -f "$library")" "$STAGE/$(basename "$library")" ;;
  esac
done
install -m 0644 "$ROOT/Scripts/linux-rv-run-e2e.py" "$ROOT/Scripts/linux-platform-key-e2e.py" "$STAGE/"
chmod 0755 "$STAGE"

"$ROOT/Scripts/throwaway-localhost-ca.sh" "$STAGE/certificates" "$BUNDLE" api.openai.com

useradd --create-home --shell /bin/bash "$OWNER"
log "driving rv run as $OWNER on $(uname -r)"

# drive DRIVER FIRST [UNSHARE-OPTION...]: FIRST runs as root in the namespaces, DRIVER as the account.
drive() {
  local driver="$1" first="$2"; shift 2
  unshare --mount --propagation private "$@" -- sh -c "
    $first && mount --bind '$STAGE/certificates/bundle.crt' '$BUNDLE' &&
    exec setpriv --reuid '$OWNER' --regid '$OWNER' --init-groups \
      env -i HOME='/home/$OWNER' USER='$OWNER' PATH=/usr/bin:/bin LANG=C.UTF-8 \
      python3 '$STAGE/$driver' '$STAGE/rv' '$STAGE/certificates'"
}
status=0
drive linux-rv-run-e2e.py true || status=$?
# The first driver's secrets and records are not this one's.
rm -rf "/home/$OWNER/.config/rv"
drive linux-platform-key-e2e.py "ip link set lo up" --net || status=$?

[[ "$status" == "0" ]] && log "PASS" || log "FAILED"
exit "$status"
