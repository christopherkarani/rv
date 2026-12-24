#!/usr/bin/env bash
# Boot the pinned agent image under real Firecracker, the way an rv box on
# Linux starts, and check it from the host over vsock.
#
#   Scripts/firecracker-e2e.sh --tap NAME [--cache DIR]
#
# Two boots, both from the configuration FirecrackerMachine writes
# (firecracker-e2e/machine.json, held equal by FirecrackerMachineTests):
#
#   1. The box: firecracker-e2e/checks.py runs commands and a terminal in
#      it, then the VM is asked to end and its disks must be clean.
#   2. The same box with a network card on tap device NAME. rv-guest-init
#      must refuse to start it. NAME must exist and be usable by this user:
#      sudo ip tuntap add NAME mode tap user "$USER"
#
# Needs a Linux host with a usable /dev/kvm, docker, curl, zstd, python3,
# e2fsprogs, cpio, and zig or musl-gcc; about 10 GB of disk under
# ${TMPDIR:-/tmp}. Nothing here runs as root on the host. Downloads are
# pinned by SHA-256 in firecracker-e2e/assets.tsv and checked on every run,
# cached or not; the image is pinned by digest in rv-microvm's
# agent-image.json.
#
# Exit 0 = every check passed, 1 = one failed, 2 = usage or this host cannot
# run it. There is no emulated fallback: Firecracker needs KVM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DATA="$ROOT/Scripts/firecracker-e2e"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/rv-firecracker-e2e"
TAP=""

say() { printf 'firecracker-e2e: %s\n' "$*" >&2; }
die() { say "$1"; exit "${2:-1}"; }
usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tap) [[ $# -ge 2 ]] || usage; TAP="$2"; shift 2 ;;
    --cache) [[ $# -ge 2 ]] || usage; CACHE="$2"; shift 2 ;;
    *) usage ;;
  esac
done
[[ "$TAP" =~ ^[A-Za-z0-9_-]{1,15}$ ]] || usage

[[ "$(uname -s)" == Linux ]] || die "needs a Linux host" 2
ARCH="$(uname -m)"
case "$ARCH" in x86_64|aarch64) ;; *) die "no pinned assets for $ARCH" 2 ;; esac
[[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is missing or not usable by this user" 2
[[ -e "/sys/class/net/$TAP" ]] || die "no tap device $TAP" 2
for tool in docker curl zstd python3 e2fsck debugfs cpio tar sha256sum timeout; do
  command -v "$tool" >/dev/null 2>&1 || die "missing tool: $tool" 2
done

mkdir -p "$CACHE"
CACHE="$(cd "$CACHE" && pwd)"
RUN="$(mktemp -d "${TMPDIR:-/tmp}/rv-fc.XXXXXX")"
VM=""
CONTAINER=""
cleanup() {
  [[ -z "$VM" ]] || kill -9 "$VM" 2>/dev/null || true
  [[ -z "$CONTAINER" ]] || docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$RUN"
}
trap cleanup EXIT

asset() { awk -F'\t' -v a="$ARCH" -v w="$1" -v f="$2" '$1 == a && $2 == w { print $f }' "$DATA/assets.tsv"; }
is_sha() { [[ -f "$2" && "$(sha256sum "$2" | cut -d' ' -f1)" == "$1" ]]; }
fetch() { curl -fsSL --retry 3 --proto '=https' "$1"; }

get_firecracker() {
  local sha member
  sha="$(asset firecracker 3)"
  member="$(asset firecracker 4)"
  if ! is_sha "$sha" "$CACHE/$sha"; then
    say "fetching Firecracker"
    fetch "$(asset firecracker 5)" > "$RUN/firecracker.tgz"
    is_sha "$sha" "$RUN/firecracker.tgz" || die "SHA-256 mismatch for Firecracker"
    mv "$RUN/firecracker.tgz" "$CACHE/$sha"
  fi
  tar -xzOf "$CACHE/$sha" "$member" > "$RUN/firecracker"
  chmod 755 "$RUN/firecracker"
}

# The kernel is one file in a 1.5 GB archive, so the pin is on the file:
# reading stops once it is out, and only it is cached.
get_kernel() {
  local sha
  sha="$(asset kernel 3)"
  if ! is_sha "$sha" "$CACHE/$sha"; then
    say "fetching the guest kernel"
    fetch "$(asset kernel 5)" 2>/dev/null | zstd -dc 2>/dev/null \
      | tar -xO --occurrence=1 "./opt/kata/share/kata-containers/$(asset kernel 4)" > "$RUN/kernel.part" || true
    is_sha "$sha" "$RUN/kernel.part" || die "SHA-256 mismatch for the guest kernel"
    mv "$RUN/kernel.part" "$CACHE/$sha"
  fi
  ln -s "$CACHE/$sha" "$RUN/vmlinux"
}

# The image is unpacked and made into a disk inside a container with no
# network: its links never touch the host, and owners need no root here.
make_disks() {
  local image
  image="$(python3 -c 'import json, sys; i = json.load(open(sys.argv[1])); print(i["repository"] + "@" + i["digest"])' \
    "$ROOT/Packages/rv-microvm/image/agent-image.json")"
  say "making the box disks from $image"
  docker pull --quiet "$image" >/dev/null
  mkdir "$RUN/disks"
  chmod 777 "$RUN/disks"
  CONTAINER="$(docker create "$image")"
  # shellcheck disable=SC2016 # expands in the container
  docker export "$CONTAINER" | docker run --rm --interactive --network none --user 0 \
    --volume "$RUN/disks:/out" --entrypoint /bin/sh "$image" -euc '
      mkdir /unpacked /label
      tar -x --numeric-owner -C /unpacked
      truncate -s 6G /out/rootfs.ext4
      mkfs.ext4 -q -F -d /unpacked /out/rootfs.ext4
      for name in project home build; do
        echo "$name" > /label/label
        truncate -s 64M "/out/$name.ext4"
        mkfs.ext4 -q -F -d /label "/out/$name.ext4"
      done
      chown "$0" /out/*.ext4' "$(id -u):$(id -g)"
  mv "$RUN"/disks/*.ext4 "$RUN/"
}

# start_vm CONFIG LOG
start_vm() {
  rm -f "$RUN/v.sock"
  "$RUN/firecracker" --no-api --config-file "$1" --id rv-e2e < /dev/null > "$2" 2>&1 &
  VM=$!
}

# wait_vm SECONDS: the VM must end by itself, with status 0.
wait_vm() {
  local status=0
  for ((i = 0; i < $1 * 10; i++)); do
    if ! kill -0 "$VM" 2>/dev/null; then
      wait "$VM" || status=$?
      VM=""
      return "$status"
    fi
    sleep 0.1
  done
  return 124
}

failures=0
result() { # result STATUS NAME
  if [[ "$1" == 0 ]]; then
    printf 'PASS %s\n' "$2"
  else
    printf 'FAIL %s\n' "$2"
    failures=$((failures + 1))
  fi
}

get_firecracker &
get_kernel &
make_disks
# `wait` alone hides a failed job.
for job in $(jobs -p); do wait "$job" || die "a download failed"; done
"$ROOT/Scripts/build-guest-init.sh" "$RUN/init.cpio" "$ARCH"

sed "s|/RUN/|$RUN/|g" "$DATA/machine.json" > "$RUN/machine.json"
python3 - "$RUN/machine.json" "$RUN/network.json" "$TAP" <<'PY'
import json, sys
machine = json.load(open(sys.argv[1]))
machine["network-interfaces"] = [{"iface_id": "eth0", "host_dev_name": sys.argv[3]}]
json.dump(machine, open(sys.argv[2], "w"))
PY

"$RUN/firecracker" --version | head -n 1 >&2
start_vm "$RUN/machine.json" "$RUN/box.log"
status=0
timeout 600 python3 "$DATA/checks.py" "$RUN/v.sock" || status=$?
result "$status" "the box's own checks"
status=0
wait_vm 30 || status=$?
result "$status" "the VM ends when it is asked to"
for name in rootfs project home build; do
  status=0
  e2fsck -fn "$RUN/$name.ext4" > "$RUN/fsck.log" 2>&1 || status=$?
  result "$status" "the $name disk is clean after the VM ended"
done
status=0
[[ "$(debugfs -R 'cat /written' "$RUN/project.ext4" 2>/dev/null)" == kept ]] || status=1
result "$status" "a file the box wrote is on the project disk"

if [[ -n "$VM" ]]; then kill -9 "$VM"; wait "$VM" 2>/dev/null || true; VM=""; fi
start_vm "$RUN/network.json" "$RUN/network.log"
status=0
wait_vm 30 || status=$?
grep -q 'rv-guest-init: FAILED the VM has a network interface' "$RUN/network.log" || status=1
if grep -q 'rv-guest-init: ready' "$RUN/network.log"; then status=1; fi
result "$status" "a VM with a network card does not start"

if [[ "$failures" -gt 0 ]]; then
  say "$failures failed; last lines of the box's console, then of the refused one:"
  tail -n 40 "$RUN/box.log" >&2
  tail -n 20 "$RUN/network.log" >&2
  exit 1
fi
printf 'firecracker-e2e: PASS (%s)\n' "$ARCH"
