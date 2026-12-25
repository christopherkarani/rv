#!/usr/bin/env bash
# Scripts/build-guest-init.sh — build the initramfs an rv box boots with
# under Firecracker: the static rv-guest-init as /init, the static
# rv-guest-relay it puts in the box, and nothing else.
#
#   Scripts/build-guest-init.sh <out.cpio> [aarch64|x86_64]
#
# Uses zig when it is installed (a bundled musl, any host). Otherwise the
# host's cc, or `musl-gcc` when present, for the host's own architecture.
set -euo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
  printf 'usage: Scripts/build-guest-init.sh <out.cpio> [aarch64|x86_64]\n' >&2
  exit 2
fi
OUT="$1"
HOST_ARCH="$(uname -m)"
[[ "$HOST_ARCH" == arm64 ]] && HOST_ARCH=aarch64
ARCH="${2:-$HOST_ARCH}"
case "$ARCH" in
  aarch64|x86_64) ;;
  *) printf 'build-guest-init: arch must be aarch64 or x86_64, not %s\n' "$ARCH" >&2; exit 2 ;;
esac
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FLAGS=(-static -s -O2 -std=c11 -Wall -Wextra -Werror)
WORK="$(mktemp -d "${TMPDIR:-/tmp}/rv-guest-init.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/root"

if command -v "${ZIG:-zig}" >/dev/null 2>&1; then
  CC=("${ZIG:-zig}" cc -target "$ARCH-linux-musl")
elif [[ "$(uname -s)" == Linux && "$ARCH" == "$HOST_ARCH" ]] && command -v musl-gcc >/dev/null 2>&1; then
  CC=(musl-gcc -idirafter /usr/include -idirafter "/usr/include/$ARCH-linux-gnu")
else
  printf 'build-guest-init: needs zig, or musl-gcc on a %s Linux host\n' "$ARCH" >&2
  exit 1
fi
"${CC[@]}" "${FLAGS[@]}" -o "$WORK/root/init" "$ROOT/Sources/rv-guest-init/rv_guest_init.c"
"${CC[@]}" "${FLAGS[@]}" -o "$WORK/root/rv-guest-relay" "$ROOT/Sources/rv-guest-relay/rv_guest_relay.c"
chmod 755 "$WORK/root/init" "$WORK/root/rv-guest-relay"
(cd "$WORK/root" && { touch -d '@0' init rv-guest-relay . 2>/dev/null || touch -t 197001010000 init rv-guest-relay .; })
(cd "$WORK/root" && printf 'init\nrv-guest-relay\n' | cpio -o -H newc -R 0:0 --quiet) > "$WORK/out.cpio"
mkdir -p "$(dirname "$OUT")"
mv "$WORK/out.cpio" "$OUT"
