#!/usr/bin/env bash
# The agent cage (rv-isolation-exec --confine with --device and --listen
# loopback, Sources/RVIsolation/LinuxAgentCage.swift) on this machine's
# own kernel: real files, real sockets, real terminals. Linux only; it
# skips, and says so, on a kernel whose Landlock is below ABI 4 or where
# the connector cannot read a caged process's sockets (a container
# without CAP_SYS_PTRACE, kernel.yama.ptrace_scope 2 or 3).
# Called by run.sh; runs alone too: agent_cage_test.sh OUT_DIRECTORY
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
OUT="${1:-$ROOT/.build/rv-c-tests}"
mkdir -p "$OUT"
CC="${CC:-cc}"

"$CC" -O2 -std=gnu11 -Wall -Wextra -I "$ROOT/Sources/RVIsolation/include" \
  -o "$OUT/rv-isolation-exec" "$ROOT/Sources/rv-isolation-exec/main.c"
"$CC" -O2 -std=gnu11 -Wall -pthread -o "$OUT/agent_cage_probe" "$ROOT/Sources/rv-c/tests/agent_cage_probe.c"
HELPER="$OUT/rv-isolation-exec"
PROBE="$OUT/agent_cage_probe"

read -r ABI FILTER <<<"$("$HELPER" --landlock-abi) x"
if [[ "$ABI" -lt 4 || "$FILTER" == "no-socket-filter" ]]; then
  printf "agent cage: skipped (Landlock ABI %s%s)\n" "$ABI" "${FILTER/x/}"
  exit 0
fi

WORK="$(mktemp -d)"
OUTSIDE_PIDS=()
cleanup() {
  for pid in "${OUTSIDE_PIDS[@]}"; do kill "$pid" 2>/dev/null || true; done
  rm -rf "$WORK"
}
trap cleanup EXIT
mkdir -p "$WORK/project" "$WORK/agent-home" "$WORK/outside"
echo secret >"$WORK/outside/secret"

# Not in a command substitution: a listener left running would hold its
# output open, and the substitution would never end.
outside_listener() {
  "$PROBE" outside "$1" </dev/null >/dev/null 2>&1 &
  OUTSIDE_PIDS+=("$!")
  for _ in $(seq 1 100); do [[ -s "$1" ]] && break; sleep 0.05; done
}
outside_listener "$WORK/proxy.port"
outside_listener "$WORK/host.port"
PROXY_PORT="$(cat "$WORK/proxy.port")"
HOST_PORT="$(cat "$WORK/host.port")"

READS=()
for path in /usr /bin /sbin /lib /lib64 /etc /proc "$OUT"; do READS+=(--read "$path"); done
BASE=(--confine 4 "${READS[@]}" --write "$WORK/project" --write "$WORK/agent-home" --write /dev/null)
AGENT=("${BASE[@]}" --device /dev/ptmx --device /dev/pts --tcp "$PROXY_PORT" --listen loopback)

failures=0
passes=0
expect() {
  local name="$1" want="$2"; shift 2
  local got=0
  "$@" 2>/dev/null </dev/null || got=$?
  if [[ "$got" == "$want" ]]; then
    passes=$((passes + 1))
  else
    printf "FAIL agent cage %s: exit %s, want %s\n" "$name" "$got" "$want" >&2
    failures=$((failures + 1))
  fi
}
agent() { "$HELPER" "${AGENT[@]}" -- "$PROBE" agent_cage_probe "$@"; }
mcp() { "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" -- "$PROBE" agent_cage_probe "$@"; }

if ! agent write "$WORK/project/probe" 2>/dev/null; then
  if "$HELPER" "${AGENT[@]}" -- "$PROBE" agent_cage_probe write "$WORK/project/probe" 2>&1 </dev/null \
    | grep -q "does not let rv connect"; then
    printf "agent cage: skipped (this host does not let the connector read a caged process's sockets)\n"
    exit 0
  fi
fi

EACCES=13
ECONNREFUSED=111

# Files: the project copy and the agent home, nothing else.
expect write-project 0 agent write "$WORK/project/made"
expect write-agent-home 0 agent write "$WORK/agent-home/made"
expect write-outside-refused "$EACCES" agent write "$WORK/outside/made"
expect read-outside-refused "$EACCES" agent read "$WORK/outside/secret"
expect read-system 0 agent read /etc/hostname

# Network: the proxy, and what the cage itself listens on.
expect connect-proxy 0 agent connect "$PROXY_PORT"
expect connect-host-port-refused "$ECONNREFUSED" agent connect "$HOST_PORT"
expect serve-loopback 0 agent serve 127.0.0.1
expect serve-wildcard-narrowed-to-loopback 0 agent serve 0.0.0.0
if [[ -e /proc/net/if_inet6 ]] && grep -q "^00000000000000000000000000000001" /proc/net/if_inet6; then
  expect serve6-wildcard-narrowed-to-loopback 0 agent serve6
  expect connect6-host-port-refused "$ECONNREFUSED" agent connect6 "$HOST_PORT"
fi
expect bind-public-refused "$EACCES" agent bind 192.0.2.1
expect listen-unbound-refused "$EACCES" agent listen-unbound
expect reuseport-refused "$EACCES" agent reuseport
expect udp-refused "$EACCES" agent udp

# Unix sockets, on every kernel: the cage reaches the ones it listens
# on, wherever Landlock let it make them, and no other program's, not
# even through a hard link made inside a write root.
"$PROBE" unix-outside "$WORK/outside/host.sock" </dev/null >/dev/null 2>&1 &
OUTSIDE_PIDS+=("$!")
for _ in $(seq 1 100); do [[ -S "$WORK/outside/host.sock" ]] && break; sleep 0.05; done
ln "$WORK/outside/host.sock" "$WORK/project/linked.sock"
ln -s "$WORK/outside/host.sock" "$WORK/project/symlinked.sock"
expect unix-serve-in-project 0 agent unix-serve "$WORK/project/own.sock"
expect unix-serve-relative 0 "$HELPER" "${AGENT[@]}" -- /bin/sh sh -c "cd '$WORK/project' && exec '$PROBE' unix-serve rel.sock"
expect unix-serve-in-shared-scratch 0 "$HELPER" "${AGENT[@]}" --temp /tmp -- "$PROBE" agent_cage_probe unix-serve "$WORK/scratch.sock"
expect unix-connect-outside-refused "$EACCES" agent unix-connect "$WORK/outside/host.sock"
expect unix-connect-hard-link-refused "$EACCES" agent unix-connect "$WORK/project/linked.sock"
expect unix-connect-symlink-refused "$EACCES" agent unix-connect "$WORK/project/symlinked.sock"
expect unix-serve-outside-refused "$EACCES" agent unix-serve "$WORK/outside/made.sock"
# Abstract names: the connector connects for the cage and keeps only a
# connection to a socket it listened on for the cage; it never hands the
# address back to the kernel, which would read it again from the cage.
"$PROBE" unix-outside-abstract "rv-agent-cage-host-$$" </dev/null >/dev/null 2>&1 &
OUTSIDE_PIDS+=("$!")
sleep 0.2
if [[ "$ABI" -ge 6 ]]; then
  expect unix-serve-abstract 0 agent unix-serve-abstract "rv-agent-cage-own-$$"
else
  expect unix-serve-abstract-refused-below-abi-6 "$EACCES" agent unix-serve-abstract "rv-agent-cage-own-$$"
fi
expect unix-connect-abstract-outside-refused "$EACCES" agent unix-connect-abstract "rv-agent-cage-host-$$"
# A second thread flipping the address between abstract and the path of
# another program's socket while the cage connects: never reached.
expect unix-flip-never-reaches-outside 210 agent unix-flip "$WORK/outside/host.sock"
if [[ "$ABI" -lt 9 ]]; then
  expect mcp-unix-refused-below-abi-9 "$EACCES" mcp unix-serve "$WORK/project/mcp.sock"
fi

# Signals: the cage's own processes only. Below ABI 6 the connector
# judges them; --signals connector makes it judge on this kernel too.
OUTSIDE_PID="${OUTSIDE_PIDS[0]}"
judged() { "$HELPER" "${AGENT[@]}" --signals connector -- "$PROBE" agent_cage_probe "$@"; }
EPERM=1
expect signal-outside-refused-by-connector "$EPERM" judged signal "$OUTSIDE_PID"
expect signal-everyone-refused-by-connector "$EPERM" judged signal-everyone
expect signal-shared-group-refused-by-connector "$EPERM" judged signal-group
expect signal-own-group-by-connector 0 judged setpgid-group
expect signal-child-by-connector 0 judged signal-child
expect signal-orphan-by-connector 0 judged signal-orphan
expect pidfd-signal-outside-refused-by-connector "$EPERM" judged pidfd-signal "$OUTSIDE_PID"
expect pidfd-signal-child-by-connector 0 judged pidfd-signal-child
# A second thread pointing the descriptor at a pidfd of a process outside
# the cage while the cage signals through it: the outside one never hears.
"$PROBE" catcher "$WORK/caught" </dev/null >/dev/null 2>&1 &
OUTSIDE_PIDS+=("$!")
CATCHER_PID="$!"
for _ in $(seq 1 100); do [[ -e "$WORK/caught.ready" ]] && break; sleep 0.05; done
expect pidfd-flip 0 judged pidfd-flip "$CATCHER_PID"
sleep 0.1
if [[ -e "$WORK/caught" ]]; then
  printf "FAIL agent cage pidfd-flip-never-reaches-outside: a process outside the cage got the signal\n" >&2
  failures=$((failures + 1))
else
  passes=$((passes + 1))
fi
expect signal-self-by-connector 0 "$HELPER" "${AGENT[@]}" --signals connector -- /bin/sh sh -c 'kill -0 $$'
if [[ "$ABI" -ge 6 ]]; then
  expect signal-outside-refused-by-landlock "$EPERM" agent signal "$OUTSIDE_PID"
  expect signal-child-under-landlock 0 agent signal-child
fi
expect signals-needs-listen 125 "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" --signals connector -- "$PROBE" agent_cage_probe write "$WORK/project/no"

# The MCP server cage is unchanged: no listening, no other port.
expect mcp-serve-refused "$EACCES" mcp serve 127.0.0.1
expect mcp-connect-host-port-refused "$EACCES" mcp connect "$HOST_PORT"
expect mcp-connect-proxy 0 mcp connect "$PROXY_PORT"

# Terminals: from ABI 5 Landlock handles device ioctl, and only --device
# paths carry it.
expect pty-with-device 0 agent pty
if [[ "$ABI" -ge 5 ]]; then
  pty_status=0
  mcp pty 2>/dev/null </dev/null || pty_status=$?
  if [[ "$pty_status" == 0 ]]; then
    printf "FAIL agent cage pty-without-device: a terminal opened without --device\n" >&2
    failures=$((failures + 1))
  else
    passes=$((passes + 1))
  fi
fi

# Malformed requests run nothing.
expect listen-needs-tcp 125 "$HELPER" "${BASE[@]}" --listen loopback -- "$PROBE" agent_cage_probe write "$WORK/project/no"
expect listen-loopback-only 125 "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" --listen any -- "$PROBE" agent_cage_probe write "$WORK/project/no"
if [[ -e "$WORK/project/no" ]]; then
  printf "FAIL agent cage: a malformed request ran the command\n" >&2
  failures=$((failures + 1))
fi

printf "agent cage (Landlock ABI %s): %d passed, %d failed\n" "$ABI" "$passes" "$failures"
[[ "$failures" == 0 ]]
