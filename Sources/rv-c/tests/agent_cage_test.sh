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
AGENT=("${BASE[@]}" --device /dev/ptmx --device /dev/pts/ptmx --device /dev/tty --terminal own --tcp "$PROXY_PORT" --listen loopback)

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
expect owner-signal-outside-refused-by-connector "$EPERM" judged owner-signal "$OUTSIDE_PID"
expect owner-signal-own-by-connector 0 judged owner-signal-own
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

# More than one port of rv's (its proxy and a box's secrets gateway), each
# named, and no other.
two_ports() { "$HELPER" "${AGENT[@]}" --tcp "$HOST_PORT" -- "$PROBE" agent_cage_probe "$@"; }
expect connect-proxy-of-two 0 two_ports connect "$PROXY_PORT"
expect connect-second-port 0 two_ports connect "$HOST_PORT"
expect same-port-twice-refused 125 "$HELPER" "${AGENT[@]}" --tcp "$PROXY_PORT" -- "$PROBE" agent_cage_probe write "$WORK/project/no"
expect five-ports-refused 125 "$HELPER" "${AGENT[@]}" --tcp 1 --tcp 2 --tcp 3 --tcp 4 -- "$PROBE" agent_cage_probe write "$WORK/project/no"
# An MCP server's cage has two at most: the proxy's and, for placeholders,
# the secrets gateway's.
server_ports() { "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" --tcp "$HOST_PORT" -- "$PROBE" agent_cage_probe "$@"; }
expect mcp-connect-proxy-of-two 0 server_ports connect "$PROXY_PORT"
expect mcp-connect-second-port 0 server_ports connect "$HOST_PORT"
expect mcp-third-port-refused 125 "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" --tcp "$HOST_PORT" --tcp 1 -- "$PROBE" agent_cage_probe write "$WORK/project/no"

# A box (--box): rv reads the nonce once when the cage is in force and
# once more when no process of it is left, whatever the agent started.
NONCE=1f2e3d4c
box() { # HOW WORDS... : what rv heard is in $WORK/told
  local how="$1"; shift
  "$PROBE" box "$how" "$WORK/told" "$HELPER" "${AGENT[@]}" --box "$NONCE" -- "$PROBE" agent_cage_probe "$@"
}
told() { # NAME WANT : what rv heard
  if [[ "$(cat "$WORK/told")" == "$2" ]]; then
    passes=$((passes + 1))
  else
    printf "FAIL agent cage %s: rv heard '%s', want '%s'\n" "$1" "$(cat "$WORK/told")" "$2" >&2
    failures=$((failures + 1))
  fi
}
gone() { # NAME PIDFILE : the process left behind is no more
  local pid; pid="$(cat "$2" 2>/dev/null || echo none)"
  if [[ "$pid" != none && ! -d "/proc/$pid" ]]; then
    passes=$((passes + 1))
  else
    printf "FAIL agent cage %s: process %s outlived the box\n" "$1" "$pid" >&2
    failures=$((failures + 1))
  fi
}
SIGKILLED=137
expect box-no-descriptors 0 box wait no-descriptors
told box-says-it-is-over "$NONCE$NONCE"
expect box-left-behind 7 box wait leave "$WORK/project/left.pid"
told box-left-behind-told "$NONCE$NONCE"
gone box-left-behind-ended "$WORK/project/left.pid"
expect box-hopping 7 box wait hop "$WORK/project/hop.pid"
told box-hopping-told "$NONCE$NONCE"
expect box-ended-by-rv "$SIGKILLED" box "term=$WORK/project/term.pid" stay "$WORK/project/term.pid"
told box-ended-by-rv-told "$NONCE$NONCE"
expect box-hung-up "$SIGKILLED" box "hup=$WORK/project/hup.pid" stay "$WORK/project/hup.pid"
told box-hung-up-told "$NONCE$NONCE"
expect box-without-rv "$SIGKILLED" box "gone=$WORK/project/gone.pid" stay "$WORK/project/gone.pid"
told box-without-rv-told "$NONCE"
gone box-ended-by-rv-gone "$WORK/project/term.pid"
gone box-hung-up-gone "$WORK/project/hup.pid"
gone box-without-rv-gone "$WORK/project/gone.pid"
# A hopping process has no pid to look up: none of the probe's may be left.
left=0
for exe in /proc/[0-9]*/exe; do
  [[ "$(readlink "$exe" 2>/dev/null)" == "$PROBE" ]] || continue
  tr '\0' '\n' <"${exe%/exe}/cmdline" 2>/dev/null | grep -qxE 'leave|hop|stay' && left=$((left + 1))
done
expect box-leaves-nothing 0 test "$left" == 0
# Parts of the kernel a box does without: EPERM whatever the kernel itself
# would say, and ENOSYS for clone3, after which libraries use clone.
EPERM=1
ENOSYS=38
for part in unshare-user unshare-net unshare-time clone-user setns bpf perf userfaultfd add-key request-key keyctl \
  log fanotify limits; do
  expect "box-kernel-$part" "$EPERM" box wait kernel "$part"
done
for part in clone3 shm sem msg mq; do
  expect "box-kernel-$part" "$ENOSYS" box wait kernel "$part"
done
if [[ "$(uname -m)" == x86_64 ]]; then
  expect box-kernel-old-times "$ENOSYS" box wait kernel old-times
fi
expect box-own-limits 0 box wait own-limits x
expect box-threads-and-children 0 box wait threads x

# What Landlock covers on no kernel: the modes, times, owners and
# attributes of files, and watching a folder. The connector carries the
# calls out in the box's own folders, and nowhere else.
is_mode() { # NAME PATH MODE
  expect "$1" 0 test "$(stat -c %a "$2")" == "$3"
}
EOPNOTSUPP=95
SECRET="$WORK/outside/secret"
OWN="$WORK/project/own"
TOOL="$OUT/agent-cage-tool"
touch "$OWN" "$TOOL"
chmod 600 "$SECRET" "$OWN" "$TOOL"
chmod 700 "$WORK/outside"
touch -d @1000 "$SECRET" "$TOOL"
ln -s "$SECRET" "$WORK/project/way-out"
ln -s own "$WORK/project/way-in"
ln -s "$WORK/outside" "$WORK/project/folder-out"
expect box-mode-inside 0 box wait mode "$OWN"
is_mode box-mode-inside-set "$OWN" 640
chmod 600 "$OWN"
expect box-mode-through-link 0 box wait mode-one "$WORK/project/way-in"
is_mode box-mode-through-link-set "$OWN" 640
expect box-mode-open 0 box wait mode-open "$OWN"
expect box-mode-errors 0 box wait mode-missing "$WORK/project/missing"
expect box-mode-outside "$EACCES" box wait mode "$SECRET"
expect box-mode-link-out "$EACCES" box wait mode-one "$WORK/project/way-out"
expect box-mode-folder-link-out "$EACCES" box wait mode-one "$WORK/project/folder-out/secret"
expect box-mode-dots-out "$EACCES" box wait mode-one "$WORK/project/../outside/secret"
expect box-mode-folder-outside "$EACCES" box wait mode-one "$WORK/outside"
expect box-mode-neighbour-outside "$EACCES" box wait mode-one "$WORK"
expect box-mode-of-a-tool "$EACCES" box wait mode-open "$TOOL"
printf -v FLIP "%s/%0$((${#SECRET} - ${#WORK} - 9))d" "$WORK/project" 0
touch "$FLIP"
chmod 600 "$FLIP"
expect box-mode-flip 0 box wait mode-flip "$SECRET" "$FLIP"
is_mode box-mode-flip-reached-inside "$FLIP" 640
expect box-times-inside 0 box wait times "$OWN"
expect box-times-open 0 box wait times-open "$OWN"
expect box-times-outside "$EACCES" box wait times "$SECRET"
expect box-times-of-a-tool "$EACCES" box wait times-open "$TOOL"
expect box-watch-inside 0 box wait watch "$WORK/project"
expect box-watch-system 0 box wait watch-only /etc
expect box-watch-outside "$EACCES" box wait watch-only "$WORK/outside"
expect box-owner-as-it-is 0 box wait owner "$OWN" "$(id -g)"
expect box-owner-other "$EPERM" box wait owner "$OWN" 12345
expect box-attribute "$EOPNOTSUPP" box wait attribute "$OWN"
is_mode box-outside-as-it-was "$SECRET" 600
is_mode box-outside-folder-as-it-was "$WORK/outside" 700
is_mode box-tool-as-it-was "$TOOL" 600
expect box-outside-times 0 test "$(stat -c %Y "$SECRET") $(stat -c %Y "$TOOL")" == "1000 1000"
rm -f "$TOOL"
expect box-needs-listen 125 "$PROBE" box wait "$WORK/told" "$HELPER" "${BASE[@]}" --tcp "$PROXY_PORT" --box "$NONCE" -- "$PROBE" agent_cage_probe write "$WORK/project/no"
expect box-nonce-is-plain 125 "$PROBE" box wait "$WORK/told" "$HELPER" "${AGENT[@]}" --box "a b" -- "$PROBE" agent_cage_probe write "$WORK/project/no"
expect box-needs-its-watcher 125 "$HELPER" "${AGENT[@]}" --box "$NONCE" -- "$PROBE" agent_cage_probe write "$WORK/project/no"

# The MCP server cage is unchanged: no listening, no other port.
expect mcp-serve-refused "$EACCES" mcp serve 127.0.0.1
expect mcp-connect-host-port-refused "$EACCES" mcp connect "$HOST_PORT"
expect mcp-connect-proxy 0 mcp connect "$PROXY_PORT"

# Terminals: from ABI 5 Landlock handles device ioctl, and only --device
# paths carry it.
expect pty-with-device 0 agent pty
expect pty-child 0 agent pty-child
expect pty-library 0 agent pty-library
# The user's other terminals: who opens one reads what is typed in it.
"$PROBE" terminal "$WORK/terminal" </dev/null >/dev/null 2>&1 &
OUTSIDE_PIDS+=("$!")
for _ in $(seq 1 100); do [[ -s "$WORK/terminal" ]] && break; sleep 0.05; done
OTHER_TERMINAL="$(cat "$WORK/terminal")"
expect terminal-uncaged 0 "$PROBE" terminal-open "$OTHER_TERMINAL"
expect terminal-outside-refused "$EACCES" agent terminal-open "$OTHER_TERMINAL"
expect box-terminal-outside-refused "$EACCES" box wait terminal-open "$OTHER_TERMINAL"
expect box-pty-child 0 box wait pty-child
expect own-terminal 0 "$PROBE" terminal-run "$HELPER" "${AGENT[@]}" -- "$PROBE" agent_cage_probe own-terminal
expect terminal-own-only 125 "$HELPER" "${BASE[@]}" --terminal other -- "$PROBE" agent_cage_probe write "$WORK/project/no"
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
