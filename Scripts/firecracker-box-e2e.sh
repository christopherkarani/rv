#!/usr/bin/env bash
# Start rv boxes under real Firecracker through rv-microvm, as rv does.
#
#   Scripts/firecracker-box-e2e.sh [--commands | --box-commands] [--cache DIR]
#
# Builds what rv installs, as a release does (rv-microvm, rv-isolation-exec, rv-guest-init.cpio)
# and gets the image and kernel rv downloads (image/build-linux.sh), then runs
# firecracker-box-proof.py: from an empty home it prepares a box, starts it
# again and again, and checks what came in, what came out, what the agent
# cannot reach and what is left when it ends.
#
# With --commands it builds rv and its workspace host as well, in debug with
# the Linux box switched on, and runs firecracker-workspace-proof.py instead:
# the same boxes, opened and closed with `rv workspace`.
#
# --box-commands does that and goes on to firecracker-commands-proof.py, which
# ends boxes with `rv box` and `rv undo`, firecracker-start-proof.py, which
# starts them with `rv box`, firecracker-agents-proof.py, which starts the
# agents with `rv claude` and the other names, firecracker-turns-proof.py,
# which rewinds one with `rv undo` and `rv term`, firecracker-ports-proof.py,
# which opens a box's dev server, and firecracker-asks-e2e.sh, which answers a
# box with `rv box approve`. These six work in the home of the account that
# runs them, so that account can't have an rv or a keyring: run them as
# another one.
#
# Scripts/firecracker-e2e.sh is the other half: the VM and Firecracker's
# limits by themselves, without a line of Swift.
#
# Needs a Linux host with a usable /dev/kvm and Landlock ABI 4, Swift, docker,
# curl, zstd, git, python3, e2fsprogs, cpio, zig or musl-gcc, and what
# build-erofs-utils.sh names, and for --box-commands dbus, gnome-keyring,
# secret-tool, xdg-open, openssl, and root through sudo; about 6 GB under ${TMPDIR:-/tmp}, beside
# docker's copy of the image. Every download is checked against a pinned
# SHA-256.
#
# Exit 0 = every check passed, 1 = one failed, 2 = usage or this host cannot
# run it. There is no emulated fallback: Firecracker needs KVM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="$ROOT/Packages/rv-microvm/image"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/rv-firecracker-e2e"
CONFIGURATION=release PROOFS=(firecracker-box-proof.py) ASKS=""
PRODUCTS=(rv-microvm rv-isolation-exec)
TOOLS=(swift docker curl zstd git python3 e2fsck dumpe2fs cpio autoconf unshare)

die() { printf 'firecracker-box-e2e: %s\n' "$1" >&2; exit "${2:-1}"; }
usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --commands | --box-commands)
      CONFIGURATION=debug PROOFS=(firecracker-workspace-proof.py)
      PRODUCTS+=(rv rv-workspace-host)
      if [[ "$1" == --box-commands ]]; then
        PROOFS+=(firecracker-commands-proof.py firecracker-start-proof.py firecracker-agents-proof.py firecracker-turns-proof.py firecracker-ports-proof.py)
        TOOLS+=(dbus-daemon dbus-send gnome-keyring-daemon secret-tool xdg-open openssl setpriv)
        # rv and rvd take the proof's own password, and only when they are given one
        # (docs/security/test-owner-presence.md).
        ASKS=1
        export RV_TEST_OWNER_PRESENCE=1
        account="$(getent passwd "$(id -u)" | cut -d: -f6)"
        [[ ! -e "$account/.config/rv" ]] || die "$account/.config/rv exists: run this from an account that has no rv" 2
      fi
      # A release build has no such switch (docs/security/linux-firecracker.md).
      export RV_LINUX_BOX=1
      shift ;;
    --cache) [[ $# -ge 2 ]] || usage; CACHE="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ "$(uname -s)" == Linux ]] || die "needs a Linux host" 2
[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is missing or not usable by this user" 2
for tool in "${TOOLS[@]}"; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool" 2
done

mkdir -p "$CACHE"
RUN="$(mktemp -d "${TMPDIR:-/tmp}/rv-fcbox.XXXXXX")"
trap 'rm -rf "$RUN"' EXIT
mkdir "$RUN/bin"

# The image needs the network and the disk, the build the processors.
{
  # The published files, once agent-image.json pins them. Before that, ones
  # made the same way.
  if python3 -I -c 'import json, sys; sys.exit(sys.argv[2] not in json.load(open(sys.argv[1])).get("linux", {}))' \
    "$IMAGE/agent-image.json" "$(uname -m)"; then
    "$IMAGE/build-linux.sh" --published --cache "$CACHE" "$RUN/image"
  else
    "$ROOT/Scripts/build-erofs-utils.sh" "$RUN/erofs"
    "$IMAGE/build-linux.sh" --fast --cache "$CACHE" --tools "$RUN/erofs" "$RUN/image"
  fi
} > "$RUN/image.log" 2>&1 &
image=$!
cd "$ROOT"
for product in "${PRODUCTS[@]}"; do
  swift build -c "$CONFIGURATION" --product "$product" >&2 || die "cannot build $product"
  cp "$(swift build -c "$CONFIGURATION" --show-bin-path)/$product" "$RUN/bin/"
done
"$ROOT/Scripts/build-guest-init.sh" "$RUN/bin/rv-guest-init.cpio"
wait "$image" || { cat "$RUN/image.log" >&2; die "cannot build the box's files"; }

failed=0
for proof in "${PROOFS[@]}"; do
  python3 "$ROOT/Scripts/$proof" --bin "$RUN/bin" --built "$RUN/image" || failed=1
done
if [[ -n "$ASKS" ]]; then
  # Only now: the proofs above are of an account without rv's service.
  swift build --product rvd >&2 || die "cannot build rvd"
  cp -R "$(swift build --show-bin-path)"/{rvd,rv_*.bundle} "$RUN/bin/"
  "$ROOT/Scripts/firecracker-asks-e2e.sh" --bin "$RUN/bin" --built "$RUN/image" || failed=1
fi
exit "$failed"
