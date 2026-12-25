#!/usr/bin/env bash
# Firecracker's cage (rv-isolation-exec --confine with --vsock,
# Sources/RVFirecracker/FirecrackerLimits.swift) on this machine's own
# kernel, with a probe in Firecracker's place: what a guest that broke out
# of its VM could do to the user. Linux only; it skips, and says so, where
# agent_cage_test.sh does.
# Called by run.sh; runs alone too: vmm_cage_test.sh OUT_DIRECTORY
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${1:-$ROOT/.build/rv-c-tests}"
mkdir -p "$OUT"
CC="${CC:-cc}"

"$CC" -O2 -std=gnu11 -Wall -Wextra -I "$ROOT/Sources/RVIsolation/include" \
  -o "$OUT/rv-isolation-exec" "$ROOT/Sources/rv-isolation-exec/main.c"
"$CC" -O2 -std=gnu11 -Wall -pthread -o "$OUT/vmm_cage_probe" "$ROOT/Sources/rv-c/tests/vmm_cage_probe.c"
HELPER="$OUT/rv-isolation-exec"
PROBE="$OUT/vmm_cage_probe"

read -r ABI FILTER <<<"$("$HELPER" --landlock-abi) x"
if [[ "$ABI" -lt 4 || "$FILTER" == "no-socket-filter" ]]; then
  printf "vmm cage: skipped (Landlock ABI %s%s)\n" "$ABI" "${FILTER/x/}"
  exit 0
fi

WORK="$(mktemp -d)"
OUTSIDE_PIDS=()
cleanup() {
  for pid in "${OUTSIDE_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/box/s" "$WORK/outside"
echo secret >"$WORK/outside/secret"
echo '{}' >"$WORK/box/firecracker.json"
echo disk >"$WORK/box/project.ext4"
SOCKET="$WORK/box/s/v.sock"

# Another program of the user's: an SSH agent, a container daemon. And one
# that listens where only rv should.
for path in "$WORK/outside/agent.sock" "${SOCKET}_6000" "@rv-vmm-cage-$$"; do
  "$PROBE" outside "$path" </dev/null >/dev/null 2>&1 &
  OUTSIDE_PIDS+=("$!")
done
for _ in $(seq 1 100); do [[ -S "$WORK/outside/agent.sock" && -S "${SOCKET}_6000" ]] && break; sleep 0.05; done

READS=(--read "$PROBE" --read "$WORK/box/firecracker.json")
for path in /lib /lib64 /usr/lib /etc/ld.so.cache; do READS+=(--read "$path"); done
CAGE=(--confine 4 "${READS[@]}" --write "$WORK/box/project.ext4" --device /dev/null --vsock "$SOCKET")

failures=0
passes=0
pass() { passes=$((passes + 1)); }
fail() { printf "FAIL vmm cage %s\n" "$1" >&2; failures=$((failures + 1)); }
expect() {
  local name="$1" want="$2"; shift 2
  local got=0
  "$@" 2>/dev/null </dev/null || got=$?
  if [[ "$got" == "$want" ]]; then pass; else fail "$name: exit $got, want $want"; fi
}
hold() { "$PROBE" holder "$SOCKET" "$WORK/helper.pid" "$HELPER" "$@"; }
vmm() { rm -f "$SOCKET"; hold "${CAGE[@]}" --parent PARENT -- "$PROBE" vmm_cage_probe "$@"; }
judged() { rm -f "$SOCKET"; hold "${CAGE[@]}" --parent PARENT --signals connector -- "$PROBE" vmm_cage_probe "$@"; }

said="$(vmm limits 2>&1 </dev/null || true)"
if grep -q "does not let rv connect" <<<"$said"; then
  printf "vmm cage: skipped (this host does not let the connector read a caged process's sockets)\n"
  exit 0
fi

EPERM=1
ENOENT=2
EACCES=13
EINVAL=22
ENOSYS=38

expect no-core-dump-no-new-privileges 0 vmm limits
expect no-descriptor-of-rvs 0 vmm descriptors

# Its own files, and nothing of the user's.
expect write-own-disk 0 vmm write "$WORK/box/project.ext4"
expect read-own-config 0 vmm read "$WORK/box/firecracker.json"
expect write-own-config-refused "$EACCES" vmm write "$WORK/box/firecracker.json"
expect write-beside-the-disk-refused "$EACCES" vmm write "$WORK/box/other"
expect write-beside-the-socket-refused "$EACCES" vmm write "$WORK/box/s/other"
expect remove-a-relay-refused "$EACCES" vmm unlink "${SOCKET}_5000"
expect read-outside-refused "$EACCES" vmm read "$WORK/outside/secret"
expect read-passwd-refused "$EACCES" vmm read /etc/passwd
expect start-a-thread 0 vmm thread
expect fork-refused "$EACCES" vmm fork
expect vfork-refused "$EACCES" vmm vfork
expect clone3-refused "$ENOSYS" vmm clone3
expect run-a-shell-refused "$EACCES" vmm exec /bin/sh

# The vsock device's socket, and rv's relays beside it.
expect bind-its-socket 0 vmm bind "$SOCKET"
expect its-socket-is-the-owners-alone 0 vmm bind-private "$SOCKET"
expect bind-elsewhere-refused "$EACCES" vmm bind "$WORK/box/s/other.sock"
expect bind-a-relay-refused "$EACCES" vmm bind "${SOCKET}_7000"
expect bind-abstract-refused "$EACCES" vmm bind "@rv-vmm-cage-own-$$"
expect connect-a-relay 0 vmm connect "${SOCKET}_5000"
expect connect-keeps-the-sockets-flags 0 vmm connect-kept "${SOCKET}_5000"
expect connect-a-port-nobody-serves "$ENOENT" vmm connect "${SOCKET}_5001"
expect connect-anothers-listener-refused "$EACCES" vmm connect "${SOCKET}_6000"
expect connect-outside-refused "$EACCES" vmm connect "$WORK/outside/agent.sock"
expect connect-abstract-refused "$EACCES" vmm connect "@rv-vmm-cage-$$"
expect connect-seqpacket-refused "$EACCES" vmm connect-seqpacket "${SOCKET}_5000"
for odd in _ _05000 _+5000 _5000x _4294967296 "_5000/../../../outside/agent.sock" 5000 ""; do
  expect "connect-odd-name-refused($odd)" "$EACCES" vmm connect "$SOCKET$odd"
done
# A second thread that rewrites the address while it is judged.
expect flipped-address-never-reaches-outside 0 vmm flip "${SOCKET}_5000" "$WORK/outside/agent.sock"

# No other socket: internet (2, 10), netlink (16), vsock (40).
for family in 2 10 16 40; do
  expect "socket-family-$family-refused" "$EACCES" vmm socket "$family" 1
done
expect udp-refused "$EACCES" vmm socket 2 2
expect datagram-refused "$EACCES" vmm datagram "$SOCKET"
expect listen-unbound-refused "$EINVAL" vmm listen-unbound

# Signals: its own threads, and nobody else.
for cage in vmm judged; do
  expect "$cage-kick-own-thread" 0 "$cage" kick
  expect "$cage-signal-outside-refused" "$EPERM" "$cage" kill "${OUTSIDE_PIDS[0]}"
  expect "$cage-signal-the-helper-refused" "$EPERM" "$cage" kill-parent
done
expect judged-descriptor-owner-outside-refused "$EPERM" judged descriptor-owner "${OUTSIDE_PIDS[0]}"

# Malformed requests run nothing.
plain() { rm -f "$SOCKET"; hold --confine 4 "${READS[@]}" "$@" -- "$PROBE" vmm_cage_probe limits; }
long="/$(printf 'x%.0s' $(seq 1 96))"
expect vsock-needs-a-parent 125 plain --vsock "$SOCKET"
expect parent-needs-a-vsock 125 plain --parent PARENT
expect another-parent-refused 125 plain --vsock "$SOCKET" --parent 1
expect vsock-with-a-port-refused 125 plain --vsock "$SOCKET" --parent PARENT --tcp 9
expect vsock-with-listen-refused 125 plain --vsock "$SOCKET" --parent PARENT --listen loopback
expect relative-vsock-refused 125 plain --vsock v.sock --parent PARENT
expect two-vsocks-refused 125 plain --vsock "$SOCKET" --vsock "$SOCKET" --parent PARENT
expect long-vsock-refused 125 plain --vsock "$long" --parent PARENT

# Its end: with the process that started it, and on a SIGTERM it ignores.
starts() { # starts OPERATION: sets HOLDER, VMM
  rm -f "$WORK/said" "$SOCKET"
  "$PROBE" holder "$SOCKET" "$WORK/helper.pid" "$HELPER" "${CAGE[@]}" --parent PARENT -- \
    "$PROBE" vmm_cage_probe "$1" </dev/null 2>"$WORK/said" &
  HOLDER=$!
  for _ in $(seq 1 100); do [[ -s "$WORK/said" ]] && break; sleep 0.05; done
  VMM="$(cat "$WORK/said")"
}
gone() { for _ in $(seq 1 60); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.05; done; return 1; }
starts run
if [[ -n "$VMM" ]] && kill -0 "$VMM"; then pass; else fail "the VM runs"; fi
kill -9 "$HOLDER"; wait "$HOLDER" 2>/dev/null || true
if gone "$VMM"; then pass; else fail "the VM ends when rv is killed"; kill -9 "$VMM"; fi
starts ignore-term
kill "$(cat "$WORK/helper.pid")"
if gone "$VMM"; then pass; else fail "a VM that ignores SIGTERM is killed"; kill -9 "$VMM"; fi
wait "$HOLDER" 2>/dev/null || true

if [[ "$failures" -gt 0 ]]; then
  printf "vmm cage: %s failed, %s passed (Landlock ABI %s)\n" "$failures" "$passes" "$ABI" >&2
  exit 1
fi
printf "vmm cage: %s passed (Landlock ABI %s)\n" "$passes" "$ABI"
