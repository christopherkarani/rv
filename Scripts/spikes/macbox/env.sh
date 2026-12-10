# Scripts/spikes/macbox/env.sh — shared settings. Source it, never run it.
# Works with macOS /bin/bash 3.2.
SPIKE_KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SPIKE_KIT/../../.." && pwd)"

# Every byte the spikes write lives under SPIKE_ROOT: the image, the lasting
# VM, snapshots, logs. It must be on an APFS volume (clones are free there)
# with about 110 GB free, and its path must have no spaces.
if [ -z "${SPIKE_ROOT:-}" ] && [ -f "$SPIKE_KIT/.spike-root" ]; then
  SPIKE_ROOT="$(cat "$SPIKE_KIT/.spike-root")"
fi
if [ -z "${SPIKE_ROOT:-}" ]; then
  printf 'macbox-spike: set SPIKE_ROOT first, for example:\n  export SPIKE_ROOT=/Volumes/YourSSD/rv-macbox-spike\n' >&2
  return 1 2>/dev/null || exit 1
fi
case "$SPIKE_ROOT" in
  /*) ;;
  *) printf 'macbox-spike: SPIKE_ROOT must be an absolute path\n' >&2; return 1 2>/dev/null || exit 1 ;;
esac
case "$SPIKE_ROOT" in
  *" "*) printf 'macbox-spike: SPIKE_ROOT must not contain spaces\n' >&2; return 1 2>/dev/null || exit 1 ;;
esac

BIN="$SPIKE_ROOT/bin"          # rv-macvm and rv-macvm-agent built from this branch
WS="$SPIKE_ROOT/ws"            # shared read-write with the guest at the same path
RESULTS="$SPIKE_ROOT/results"  # one log per run, plus summary.txt
IMAGE="${SPIKE_IMAGE:-spike}"
PROXY_PORT="${SPIKE_PROXY_PORT:-18080}"
export SPIKE_ROOT
