#!/usr/bin/env bash
# Compile and run C JSON-escape unit tests. Not an SPM target.
set -euo pipefail
# Cases below pin the default fallback posture; an operator's own setting
# must not leak in.
unset RV_HOOK_WHEN_DOWN

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
SRC="$ROOT/Sources/rv-c"
OUT="${RV_C_TEST_OUT:-$ROOT/.build/rv-c-tests}"
TEST_MACH_SERVICE=""

OS="$(uname -s)"
ARCH="$(uname -m)"
CLANG_OS_FLAGS=()
case "$OS" in
  Darwin)
    if [[ "$ARCH" != "arm64" ]]; then
      printf "rv-c tests: Apple Silicon only\n" >&2
      exit 1
    fi
    CLANG_OS_FLAGS=(-arch arm64 -mmacosx-version-min=15.0 -framework Security -framework CoreFoundation)
    # The hook under test asks a Mach service nobody registers, so a live
    # rvd on the machine running the tests (a self-hosted runner is
    # someone's real Mac) is never asked and never answers for a test.
    TEST_MACH_SERVICE="dev.rv.rvc-test.unregistered"
    ;;
  Linux)
    case "$ARCH" in
      aarch64|x86_64) ;;
      *)
        printf "rv-c tests: Linux aarch64 or x86_64 only\n" >&2
        exit 1
        ;;
    esac
    ;;
  *)
    printf "rv-c tests: macOS 15 Apple Silicon, or Linux aarch64/x86_64\n" >&2
    exit 1
    ;;
esac

mkdir -p "$OUT"

# Every C unit compiles warning-free under -Wextra. RV_C_SANITIZE=1 builds
# the same tests with AddressSanitizer and UndefinedBehaviorSanitizer and
# makes the first report fatal (CI runs both on Linux).
CFLAGS=(-Os -std=c11 -Wall -Wextra -Werror)
if [[ "${RV_C_SANITIZE:-0}" == "1" ]]; then
  CFLAGS=(-O1 -g -std=c11 -Wall -Wextra -Werror
    "-fsanitize=address,undefined" -fno-sanitize-recover=all -fno-omit-frame-pointer)
  export ASAN_OPTIONS="${ASAN_OPTIONS:-abort_on_error=1:detect_leaks=1}"
  export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}"
fi
clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/json_escape_test" \
  "$SRC/tests/json_escape_test.c" \
  "$SRC/json_escape.c"
"$OUT/json_escape_test"

clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/json_reply_test" \
  "$SRC/tests/json_reply_test.c" \
  "$SRC/json_escape.c" \
  "$SRC/json_reply.c"
"$OUT/json_reply_test"

clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/hook_fallback_test" \
  "$SRC/tests/hook_fallback_test.c" \
  "$SRC/json_escape.c" \
  "$SRC/hook_fallback.c"
"$OUT/hook_fallback_test"

clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/observe_gate_test" \
  "$SRC/tests/observe_gate_test.c" \
  "$SRC/json_escape.c" \
  "$SRC/json_reply.c" \
  "$SRC/observe_gate.c"
"$OUT/observe_gate_test"

clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/rvd_state_test" \
  "$SRC/tests/rvd_state_test.c" \
  "$SRC/rvd_state.c"
"$OUT/rvd_state_test"

if [[ "$OS" == "Darwin" ]]; then
  # Trust manifest parsing is Darwin-only (Linux pins the sibling rvd).
  clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
    -I "$SRC" \
    -o "$OUT/daemon_trust_test" \
    "$SRC/tests/daemon_trust_test.c"
  "$OUT/daemon_trust_test"
fi

clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/evaluation_route_test" \
  "$SRC/tests/evaluation_route_test.c"
# Shared vectors: the same file drives EvaluationRouteTests.sharedVectorsMatchC
# on the Swift side. A vector both harnesses disagree on fails both suites.
"$OUT/evaluation_route_test" "$SRC/tests/evaluation_route_vectors.tsv"

# Overlong-row guard: a 4095-content-byte row (+ newline = 4096 bytes) needs
# NUL room the 4096-byte fgets buffer lacks, so C must fail loudly with the
# overlong diagnostic instead of mis-parsing a fragment Swift parses whole.
OVERLONG="$OUT/overlong-vectors.tsv"
cp "$SRC/tests/evaluation_route_vectors.tsv" "$OVERLONG"
awk 'BEGIN { for (i = 0; i < 4075; i++) printf "9"; print ".0.0\t1.0.0\tinProcess" }' >> "$OVERLONG"
set +e
"$OUT/evaluation_route_test" "$OVERLONG" 2>"$OUT/overlong.err"
overlong_st=$?
set -e
if [[ "$overlong_st" -eq 0 ]] || ! grep -q "overlong" "$OUT/overlong.err"; then
  printf "rv-c tests: overlong vector row must fail evaluation_route_test with the overlong diagnostic\n" >&2
  exit 1
fi

# Observe fallback inputs are pinned to fixtures at compile time so the
# operator's own ~/.config/rv/config.json and managed policy never leak in.
OBSERVE_CONFIG_DIR="$OUT/observe-config"
OBSERVE_CONFIG="$OBSERVE_CONFIG_DIR/config.json"
OBSERVE_MANAGED="$OUT/observe-managed"
RVD_STATE="$OBSERVE_CONFIG_DIR/rvd-state"
rm -rf "$OBSERVE_CONFIG_DIR" "$OBSERVE_MANAGED"
mkdir -p "$OBSERVE_CONFIG_DIR"
# Linux: the uid-derived runtime root (/run/user in release builds) is
# pinned to a short fixture too, so a live rvd is never poked and the
# socket path fits sockaddr_un under deep checkouts.
RUNTIME_ROOT="$(mktemp -d /tmp/rv-c-run.XXXXXX)"
trap 'rm -rf "$RUNTIME_ROOT"' EXIT
OWNER_RUNTIME="$RUNTIME_ROOT/$(id -u)"
# Hook miss notes land here, never in the operator's ~/.config/rv.
MISS_NOTES="$RUNTIME_ROOT/hook-misses.jsonl"
clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -DRV_HOOK_OBSERVE_CONFIG_PATH="\"$OBSERVE_CONFIG\"" \
  -DRV_HOOK_MANAGED_POLICY_DIR="\"$OBSERVE_MANAGED\"" \
  -DRV_HOOK_RVD_STATE_PATH="\"$RVD_STATE\"" \
  -DRV_HOOK_USER_RUNTIME_ROOT="\"$RUNTIME_ROOT\"" \
  -DRV_HOOK_MISS_PATH="\"$MISS_NOTES\"" \
  ${TEST_MACH_SERVICE:+-DRV_MACH_SERVICE="\"$TEST_MACH_SERVICE\""} \
  -o "$OUT/rv" \
  "$SRC/json_escape.c" \
  "$SRC/json_reply.c" \
  "$SRC/daemon_trust.c" \
  "$SRC/hook_fallback.c" \
  "$SRC/observe_gate.c" \
  "$SRC/local_eval.c" \
  "$SRC/rvd_state.c" \
  "$SRC/rv.c"

# Pipe hosts must match the Swift HookHost enum exactly. Invalid hosts exec
# rv-cli before the socket/XPC door, so a missing name is silent
# miss-as-operator. Derived from the source of truth, never hard-coded.
HOOK_HOST_SWIFT="$ROOT/Sources/RVDomain/HookHost.swift"
HOSTS="$(awk '
  /^public enum HookHost:/ { inside = 1; next }
  inside && /^}/ { exit }
  inside && /^    case [a-z]+$/ { print $2 }
' "$HOOK_HOST_SWIFT" | sort)"
C_HOSTS="$(awk '
  /static int is_valid_host/,/^}/ {
    line = $0
    while (match(line, /strcmp\(s, "[a-z]+"\)/)) {
      chunk = substr(line, RSTART, RLENGTH)
      sub(/^strcmp\(s, "/, "", chunk)
      sub(/"\)$/, "", chunk)
      print chunk
      line = substr(line, RSTART + RLENGTH)
    }
  }
' "$SRC/rv.c" | sort)"
if [[ -z "$HOSTS" || "$HOSTS" != "$C_HOSTS" ]]; then
  printf "rv-c tests: is_valid_host must accept exactly the HookHost cases\n" >&2
  printf "HookHost: %s\nrv.c:     %s\n" "$(echo $HOSTS)" "$(echo $C_HOSTS)" >&2
  exit 1
fi
# Shipped host templates must name only HookHost cases.
for tmpl_host in $(grep -ho -- '--host [a-z]*' "$ROOT"/Sources/RVHooks/Resources/hosts/*.tmpl | awk '{ print $2 }' | sort -u); do
  if ! grep -qx "$tmpl_host" <<<"$HOSTS"; then
    printf "rv-c tests: template host %s is not a HookHost case\n" "$tmpl_host" >&2
    exit 1
  fi
done

if [[ "$OS" == "Darwin" ]]; then
  if otool -L "$OUT/rv" | grep -E 'Frameworks/Foundation\.framework|CFNetwork' >/dev/null; then
    printf "rv-c tests: C rv must not link Foundation or CFNetwork\n" >&2
    otool -L "$OUT/rv" >&2
    exit 1
  fi
fi

PROBE="$OUT/argv-probe"
rm -rf "$PROBE"
mkdir -p "$PROBE"
cp "$OUT/rv" "$PROBE/rv"
cat > "$PROBE/rv-cli" <<'EOF'
#!/bin/sh
{
  printf '%s\n' "$0"
  printf '%s\n' "$@"
} > "${RV_C_ARGV_LOG:?}"
cat > "${RV_C_STDIN_LOG:-/dev/null}"
exit 17
EOF
chmod 755 "$PROBE/rv-cli"

# The installed front door must locate its real sibling even when argv[0]
# comes from PATH or is deliberately forged. HOME is never a code locator.
for invocation in path forged; do
  log="$OUT/$invocation.argv"
  set +e
  if [[ "$invocation" == "path" ]]; then
    PATH="$PROBE:/usr/bin:/bin" HOME="$PROBE" RV_C_ARGV_LOG="$log" rv opencode < /dev/null
  else
    HOME="$PROBE" RV_C_ARGV_LOG="$log" /bin/bash -c 'exec -a untrusted-argv-zero "$1" opencode' _ "$PROBE/rv" < /dev/null
  fi
  st=$?
  set -e
  if [[ "$st" -ne 17 || ! -f "$log" ]]; then
    printf 'rv-c tests: %s invocation did not execute the installed sibling (exit %s)\n' "$invocation" "$st" >&2
    exit 1
  fi
done

expect_exec() {
  local name="$1"
  shift
  local log="$OUT/$name.argv"
  local st
  set +e
  RV_C_ARGV_LOG="$log" "$PROBE/rv" "$@" </dev/null
  st=$?
  set -e
  if [[ "$st" -ne 17 ]]; then
    printf "rv-c tests: %s expected exec rv-cli exit 17, got %s\n" "$name" "$st" >&2
    exit 1
  fi
  if [[ ! -f "$log" ]]; then
    printf "rv-c tests: %s did not exec rv-cli\n" "$name" >&2
    exit 1
  fi
}

expect_exec help hook --help
if ! grep -q -- '--help' "$OUT/help.argv"; then
  printf "rv-c tests: help argv missing --help\n" >&2
  exit 1
fi

expect_exec invalid_host hook --host nope
if ! grep -q -- 'nope' "$OUT/invalid_host.argv"; then
  printf "rv-c tests: invalid host argv missing nope\n" >&2
  exit 1
fi

expect_exec operator test --plain
if ! grep -q -- 'test' "$OUT/operator.argv"; then
  printf "rv-c tests: operator argv missing test\n" >&2
  exit 1
fi

# Host deny wire must match the Swift codecs (RVHooks/*HostCodec.swift):
# exact keys, exit code, and Codex blocking stderr. Every HookHost needs an
# explicit expectation here, so a new host cannot inherit a guessed shape.
check_deny() {
  python3 - "$@" <<'PY'
import json
import sys

host, out_path, err_path, status, want = sys.argv[1:6]
status = int(status)
text = open(out_path, encoding="utf-8").read()
err = open(err_path, encoding="utf-8").read()
if not text.endswith("\n") or text.count("\n") != 1:
    raise SystemExit("%s: deny must be one JSON line, got %r" % (host, text))
obj = json.loads(text)
leftover = {"grok": 0, "antigravity": 0, "pi": 1, "opencode": 1, "openclaw": 1, "hermes": 1}
if host in leftover:
    expect_status = leftover[host]
    assert set(obj) == {"decision", "reason"} and obj["decision"] == "deny", (host, obj)
    reason = obj["reason"]
elif host == "codex":
    expect_status = 2
    assert set(obj) == {"decision", "reason"} and obj["decision"] == "block", (host, obj)
    reason = obj["reason"]
    assert err == reason + "\n", ("codex stderr must carry the blocking reason", err)
elif host in ("claude", "muse"):
    expect_status = 0
    keys = {"hookSpecificOutput"} | ({"systemMessage"} if host == "claude" else set())
    assert set(obj) == keys, (host, obj)
    hso = obj["hookSpecificOutput"]
    assert set(hso) == {"hookEventName", "permissionDecision", "permissionDecisionReason"}, (host, hso)
    assert hso["hookEventName"] == "PreToolUse" and hso["permissionDecision"] == "deny", (host, hso)
    reason = hso["permissionDecisionReason"]
    if host == "claude":
        assert obj["systemMessage"] == reason, (host, obj)
elif host == "cursor":
    expect_status = 0
    assert set(obj) == {"permission", "user_message", "agent_message"}, (host, obj)
    # The agent reads the same stop as the person (B1).
    reason = obj["user_message"]
    assert obj["permission"] == "deny" and obj["agent_message"] == reason, (host, obj)
else:
    raise SystemExit("rv-c tests: no expected deny wire for HookHost %s" % host)
if status != expect_status:
    raise SystemExit("%s: deny exit %d, want %d" % (host, status, expect_status))
if not reason or want not in reason:
    raise SystemExit("%s: reason %r missing %r" % (host, reason, want))
# One plain card for every stop: headline with the why, then one
# sentence naming the owner's fix. No rule id in the text.
lines = reason.split("\n")
if not lines[0].startswith("\u2715 rv stopped this \u00b7 ") or "rv.hook/" in reason:
    raise SystemExit("%s: stop must open with the plain headline, got %r" % (host, lines[0]))
again = "rv is restarting itself. Run the same command again in about 5 seconds. If it stops again, ask "
if len(lines) != 2 or not (lines[1].startswith("Don't retry it yet. Ask ") or lines[1].startswith(again)):
    raise SystemExit("%s: stop shape mismatch %r" % (host, reason))
if "allow-once" in reason or "unlock" in reason or "\x1b" in reason:
    raise SystemExit("%s: stop must not offer an unlock or colour %r" % (host, reason))
PY
}

# Substrings of the hook_fallback.c messages (classified, not a generic sentence).
REASON_INPUT="rv couldn't read this request, so nothing ran"
REASON_OVERSIZE="rv couldn't read this request, so nothing ran"
REASON_UNREACHABLE="rv wasn't running, so nothing ran"
REASON_CONNECTION='rv lost its connection before it answered'
REASON_REJECTED="rv's background service failed its identity check"
REASON_PROTOCOL="rv's background service sent a reply rv can't read"
REASON_TIMEOUT="rv was too slow to answer, so nothing ran"
REASON_STOPPED="rv's background service stopped or crashed"

# Every host denies malformed input directly; an executable CLI sibling must
# never receive authority-bearing fallback input.
host_count=0
for host in $HOSTS; do
  host_count=$((host_count + 1))
  log="$OUT/deny-$host.argv"
  rm -f "$log"
  set +e
  printf 'a\0b' | RV_C_ARGV_LOG="$log" "$PROBE/rv" hook --host "$host" >"$OUT/deny-$host.json" 2>"$OUT/deny-$host.err"
  status=$?
  set -e
  if [[ -e "$log" ]]; then
    printf 'rv-c tests: %s fallback must deny without invoking CLI\n' "$host" >&2
    exit 1
  fi
  if ! check_deny "$host" "$OUT/deny-$host.json" "$OUT/deny-$host.err" "$status" "$REASON_INPUT"; then
    printf 'rv-c tests: %s malformed-input denial wire mismatch\n' "$host" >&2
    exit 1
  fi
done

# Well-formed input with no reachable daemon names the cause, never a
# generic auth sentence. RV_HOOK_WHEN_DOWN=deny pins the deny wire on the
# ask-capable hosts (Claude, Cursor) too. Linux leaves XDG_RUNTIME_DIR unset,
# so the hook uses the (empty) fixture uid-derived runtime dir; Darwin asks
# the unregistered TEST_MACH_SERVICE, so nothing answers. The identity and
# connection reasons stay accepted there for older XPC behaviour.
for host in $HOSTS; do
  log="$OUT/down-$host.argv"
  rm -f "$log"
  set +e
  printf '{}' | env -u XDG_RUNTIME_DIR RV_HOOK_WHEN_DOWN=deny RV_C_ARGV_LOG="$log" "$PROBE/rv" hook --host "$host" >"$OUT/down-$host.json" 2>"$OUT/down-$host.err"
  status=$?
  set -e
  if [[ -e "$log" ]]; then
    printf 'rv-c tests: %s no-daemon path must deny without invoking CLI\n' "$host" >&2
    exit 1
  fi
  if check_deny "$host" "$OUT/down-$host.json" "$OUT/down-$host.err" "$status" "$REASON_UNREACHABLE" 2>/dev/null; then
    continue
  fi
  if [[ "$OS" == "Darwin" ]] \
    && { check_deny "$host" "$OUT/down-$host.json" "$OUT/down-$host.err" "$status" "$REASON_REJECTED" 2>/dev/null \
      || check_deny "$host" "$OUT/down-$host.json" "$OUT/down-$host.err" "$status" "$REASON_CONNECTION" 2>/dev/null; }; then
    continue
  fi
  printf 'rv-c tests: %s no-daemon deny must name the unreachable service\n' "$host" >&2
  cat "$OUT/down-$host.json" >&2
  exit 1
done

# Each of those stops left one miss note: time, agent and reason, never
# a byte of the request.
python3 - "$MISS_NOTES" $HOSTS <<'PY'
import json, sys
path, hosts = sys.argv[1], sys.argv[2:]
rows = [json.loads(line) for line in open(path, encoding="utf-8")]
if sorted(r["agent"] for r in rows) != sorted(hosts):
    raise SystemExit("rv-c tests: one miss note per stopped host, got %r" % rows)
for r in rows:
    if set(r) - {"at", "agent", "reason", "waited_ms"} or not r["reason"].startswith("rv.hook/"):
        raise SystemExit("rv-c tests: miss note holds more than time, agent and reason: %r" % r)
PY
rm -f "$MISS_NOTES"

# Oversized input must also deny without invoking a replay child.
set +e
head -c 1048577 /dev/zero | tr '\0' 'x' | RV_C_ARGV_LOG="$OUT/oversize.argv" "$PROBE/rv" hook --host codex >"$OUT/oversize.json" 2>"$OUT/oversize.err"
oversize_status=${PIPESTATUS[2]}
set -e
if [[ -e "$OUT/oversize.argv" ]] \
  || ! check_deny codex "$OUT/oversize.json" "$OUT/oversize.err" "$oversize_status" "$REASON_OVERSIZE"; then
  printf 'rv-c tests: oversized hook must deny without CLI replay\n' >&2
  exit 1
fi

EMPTY="$OUT/empty-home"
rm -rf "$EMPTY"
mkdir -p "$EMPTY"
mkdir -p "$EMPTY/.local/bin"
printf '#!/bin/sh\nexit 19\n' > "$EMPTY/.local/bin/rv-cli"
chmod 755 "$EMPTY/.local/bin/rv-cli"
set +e
HOME="$EMPTY" "$OUT/rv" hook --help
miss_st=$?
set -e
if [[ "$miss_st" -ne 2 ]]; then
  printf "rv-c tests: missing rv-cli must exit 2 (Grok deny), got %s\n" "$miss_st" >&2
  exit 1
fi

# Broken-sibling operator argv: non-hook commands must name the missing
# sibling on stderr so doctor stays reachable in the state it diagnoses.
BROKEN="$OUT/broken-operator"
rm -rf "$BROKEN"
mkdir -p "$BROKEN"
set +e
HOME="$BROKEN" "$OUT/rv" doctor 2>"$BROKEN/err"
broken_st=$?
set -e
if [[ "$broken_st" -ne 2 ]]; then
  printf "rv-c tests: broken-sibling operator argv must exit 2, got %s\n" "$broken_st" >&2
  exit 1
fi
if ! grep -q "rv-cli not found" "$BROKEN/err"; then
  printf "rv-c tests: broken-sibling operator argv must explain the missing sibling on stderr\n" >&2
  cat "$BROKEN/err" >&2
  exit 1
fi

# Daemon down: RV_HOOK_WHEN_DOWN rendering at the process boundary. Linux
# unsets XDG_RUNTIME_DIR so the hook uses the fixture uid-derived runtime
# dir, which has no socket (ENOENT); Darwin asks TEST_MACH_SERVICE, which
# nothing registers, and skips if something ever does — a live service
# must never be poked by unit tests.
DOWN_ENV=()
down_ready=1
if [[ "$OS" == "Linux" ]]; then
  DOWN_ENV=(-u XDG_RUNTIME_DIR)
elif launchctl print "gui/$(id -u)/$TEST_MACH_SERVICE" >/dev/null 2>&1; then
  down_ready=0
  printf 'rv-c tests: %s is registered; skipping daemon-down cases\n' "$TEST_MACH_SERVICE"
fi

expect_down() {
  local name="$1" host="$2" mode="$3" want_status="$4" marker="$5"
  local reason="${6:-$REASON_UNREACHABLE}"
  local st
  rm -f "$OUT/down-$name.argv"
  set +e
  printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} ${mode:+RV_HOOK_WHEN_DOWN="$mode"} \
      RV_C_ARGV_LOG="$OUT/down-$name.argv" "$PROBE/rv" hook --host "$host" \
      >"$OUT/down-$name.json" 2>"$OUT/down-$name.err"
  st=$?
  set -e
  if [[ "$st" -ne "$want_status" || -e "$OUT/down-$name.argv" ]]; then
    printf 'rv-c tests: down %s expected exit %s without CLI, got %s\n' "$name" "$want_status" "$st" >&2
    exit 1
  fi
  if [[ -z "$marker" ]]; then
    if [[ -s "$OUT/down-$name.json" ]]; then
      printf 'rv-c tests: down %s must print nothing\n' "$name" >&2
      exit 1
    fi
  elif ! grep -q "$marker" "$OUT/down-$name.json" \
    || ! grep -q "$reason" "$OUT/down-$name.json"; then
    printf 'rv-c tests: down %s missing %s / %s\n' "$name" "$marker" "$reason" >&2
    cat "$OUT/down-$name.json" >&2
    exit 1
  fi
}

# rvd not running (unreachable or stopped) under the default RV_HOOK_WHEN_DOWN (SPEC build 29):
# the host's allow wire (exit 0), the down notice on stderr, no CLI, and
# one miss note for this host and class (rv shows how long it wasn't
# checking). <reason> is the miss note's rule id.
NOTICE_DOWN_ALLOW='rv did not check this: rvd is not running'
expect_down_allow() {
  local name="$1" host="$2" mode="$3" want_out="$4" rule="${5:-rv.hook/unreachable}"
  local st
  rm -f "$OUT/down-$name.argv" "$MISS_NOTES"
  set +e
  printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} ${mode:+RV_HOOK_WHEN_DOWN="$mode"} \
      RV_C_ARGV_LOG="$OUT/down-$name.argv" "$PROBE/rv" hook --host "$host" \
      >"$OUT/down-$name.json" 2>"$OUT/down-$name.err"
  st=$?
  set -e
  if [[ "$st" -ne 0 || -e "$OUT/down-$name.argv" ]] \
    || [[ "$(cat "$OUT/down-$name.json")" != "$want_out" ]] \
    || ! grep -q "$NOTICE_DOWN_ALLOW" "$OUT/down-$name.err" \
    || grep -q 'RV observe mode' "$OUT/down-$name.err"; then
    printf 'rv-c tests: down %s expected the default allow wire %s, got exit %s\n' "$name" "$want_out" "$st" >&2
    cat "$OUT/down-$name.json" "$OUT/down-$name.err" >&2
    exit 1
  fi
  if ! grep -q "\"agent\":\"$host\",\"reason\":\"$rule\"" "$MISS_NOTES" 2>/dev/null; then
    printf 'rv-c tests: down %s must leave a %s miss note for %s\n' "$name" "$rule" "$host" >&2
    cat "$MISS_NOTES" >&2 2>/dev/null || true
    exit 1
  fi
  rm -f "$MISS_NOTES"
}

if [[ "$down_ready" -eq 1 ]]; then
  # Unset (or any value but ask/deny) runs the call, noted, when rvd is not
  # running: rvd down is not a stop-list rule. A running rvd that does not
  # answer (timeout, dropped connection) stops (below).
  expect_down_allow claude-default claude "" ''
  expect_down_allow claude-junk claude "bogus" ''
  expect_down_allow claude-allow claude allow ''
  expect_down_allow cursor-default cursor "" '{"permission":"allow"}'
  expect_down_allow antigravity-default antigravity "" '{"decision":"allow"}'
  expect_down_allow codex-default codex "" ''
  expect_down_allow opencode-default opencode "" ''
  expect_down_allow muse-default muse "" ''
  # An explicit ask keeps the native prompt for an absent daemon.
  expect_down claude-ask claude ask 0 '"permissionDecision":"ask"'
  expect_down cursor-ask cursor ask 0 '"permission":"ask"'
  expect_down pi-ask pi ask 0 '"decision":"ask"'
  expect_down opencode-ask opencode ask 0 '"decision":"ask"'
  expect_down claude-deny claude deny 0 '"permissionDecision":"deny"'
  expect_down codex-deny codex deny 2 '"decision":"block"'
  expect_down opencode-deny opencode deny 1 '"decision":"deny"'
  # Muse has no ask primitive: its deny wire (hookSpecificOutput, exit 0).
  expect_down muse-ask muse ask 0 '"permissionDecision":"deny"'
  if [[ ! -s "$OUT/down-codex-deny.err" ]]; then
    printf 'rv-c tests: Codex down fallback requires blocking stderr\n' >&2
    exit 1
  fi
  # rv doctor's proof call keeps guarding with rvd down (it proves the hook
  # stops), as under rv observe on.
  set +e
  printf '{"rv_proof":"%064d","tool_name":"Bash","tool_input":{"command":"ls"}}' 0 \
    | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} "$PROBE/rv" hook --host claude >"$OUT/down-proof.json" 2>/dev/null
  set -e
  if ! grep -q '"permissionDecision":"deny"' "$OUT/down-proof.json"; then
    printf 'rv-c tests: a doctor proof call must stay a stop with rvd down\n' >&2
    cat "$OUT/down-proof.json" >&2
    exit 1
  fi
  # Malformed input stays a deny whatever RV_HOOK_WHEN_DOWN says.
  set +e
  printf 'a\0b' | RV_HOOK_WHEN_DOWN=allow "$PROBE/rv" hook --host claude >"$OUT/input-allow.json" 2>/dev/null
  st=$?
  set -e
  if [[ "$st" -ne 0 ]] || ! grep -q '"permissionDecision":"deny"' "$OUT/input-allow.json" \
    || ! grep -q "couldn't read this request" "$OUT/input-allow.json"; then
    printf 'rv-c tests: malformed input must deny regardless of RV_HOOK_WHEN_DOWN\n' >&2
    exit 1
  fi
  printf 'rv-c daemon-down fallback: default allow and ask/deny rendering passed\n'

  # Observe mode in the owner's config, under the opt-in RV_HOOK_WHEN_DOWN=ask:
  # an unreachable daemon steps aside with the host's allow wire and a
  # stderr notice. RV_GUARD_MODE and RV_HOOK_WHEN_DOWN never turn it on; an
  # explicit RV_HOOK_WHEN_DOWN=deny, a per-host block or an organization
  # policy directory keeps the normal ask/deny fallback.
  expect_observe() {
    local name="$1" host="$2" want_out="$3"
    local st
    rm -f "$OUT/observe-$name.argv"
    set +e
    printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
      | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} RV_HOOK_WHEN_DOWN=ask \
        RV_C_ARGV_LOG="$OUT/observe-$name.argv" "$PROBE/rv" hook --host "$host" \
        >"$OUT/observe-$name.json" 2>"$OUT/observe-$name.err"
    st=$?
    set -e
    if [[ "$st" -ne 0 || -e "$OUT/observe-$name.argv" ]] \
      || [[ "$(cat "$OUT/observe-$name.json")" != "$want_out" ]] \
      || ! grep -q 'RV observe mode: daemon unavailable' "$OUT/observe-$name.err"; then
      printf 'rv-c tests: observe %s expected allow wire %s, got exit %s\n' "$name" "$want_out" "$st" >&2
      cat "$OUT/observe-$name.json" "$OUT/observe-$name.err" >&2
      exit 1
    fi
  }
  printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"
  chmod 600 "$OBSERVE_CONFIG"
  expect_observe claude claude ''
  expect_observe codex codex ''
  expect_observe opencode opencode ''
  expect_observe cursor cursor '{"permission":"allow"}'
  expect_observe antigravity antigravity '{"decision":"allow"}'
  # Malformed input still denies under observe.
  set +e
  printf 'a\0b' | "$PROBE/rv" hook --host claude >"$OUT/observe-input.json" 2>/dev/null
  set -e
  if ! grep -q '"permissionDecision":"deny"' "$OUT/observe-input.json"; then
    printf 'rv-c tests: malformed input must deny under observe\n' >&2
    exit 1
  fi
  expect_down observe-explicit-deny claude deny 0 '"permissionDecision":"deny"'
  printf '{"guard":{"mode":"observe","hosts":{"claude":"block"}}}' > "$OBSERVE_CONFIG"
  expect_down observe-host-block claude ask 0 '"permissionDecision":"ask"'
  # Under the default the owner's observe mode changes nothing: the down
  # allow, noted, whatever guard.mode is.
  printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"
  expect_down_allow observe-default claude "" ''
  mkdir -p "$OBSERVE_MANAGED"
  expect_down observe-managed claude ask 0 '"permissionDecision":"ask"'
  rmdir "$OBSERVE_MANAGED"
  printf '{"guard":{"mode":"enforce"}}' > "$OBSERVE_CONFIG"
  expect_down_allow enforce-default claude "" ''
  set +e
  printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
    | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} RV_GUARD_MODE=observe RV_HOOK_WHEN_DOWN=observe \
      "$PROBE/rv" hook --host claude >"$OUT/observe-env.json" 2>"$OUT/observe-env.err"
  set -e
  if grep -q 'RV observe mode' "$OUT/observe-env.err" || ! grep -q "$NOTICE_DOWN_ALLOW" "$OUT/observe-env.err"; then
    printf 'rv-c tests: RV_GUARD_MODE / RV_HOOK_WHEN_DOWN must not enable observe fallback\n' >&2
    exit 1
  fi
  rm -f "$MISS_NOTES"
  printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"

  # rvd state marker (rvd_state.h), under the opt-in ask: observe steps
  # aside only when rvd never ran here (no marker) or a restart was
  # announced and is still due. An rvd that ran and then stopped or crashed
  # takes the RV_HOOK_WHEN_DOWN=ask prompt (STOPPED), like an absent rvd. Under the default the marker is
  # never read: STOPPED, like every down class, runs, noted.
  write_rvd_state() {
    rm -f "$RVD_STATE"
    printf '%s' "$1" > "$RVD_STATE"
    chmod "${2:-600}" "$RVD_STATE"
  }
  now="$(date +%s)"
  write_rvd_state $'armed\n'
  expect_down state-armed claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  expect_down state-armed-cursor cursor ask 0 '"permission":"ask"' "$REASON_STOPPED"
  expect_down state-armed-codex codex ask 2 '"decision":"block"' "$REASON_STOPPED"
  expect_down state-armed-opencode opencode ask 0 '"decision":"ask"' "$REASON_STOPPED"
  expect_down state-armed-deny claude deny 0 '"permissionDecision":"deny"'
  expect_down_allow state-armed-default claude "" ''
  if grep -q 'allowed without being checked' "$OUT/down-state-armed.err"; then
    printf 'rv-c tests: an armed marker must not take the observe path\n' >&2
    exit 1
  fi
  write_rvd_state "restarting $((now + 60))"$'\n'
  expect_observe state-restarting claude ''
  expect_observe state-restarting-cursor cursor '{"permission":"allow"}'
  write_rvd_state "restarting $((now - 5))"$'\n'
  expect_down state-expired claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  write_rvd_state "restarting $((now + 86400))"$'\n'
  expect_down state-far-future claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  write_rvd_state $'allow\n'
  expect_down state-garbage claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  write_rvd_state "restarting $((now + 60))"$'\n' 666
  expect_down state-world-writable claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  rm -f "$RVD_STATE"
  printf 'restarting %s\n' "$((now + 60))" > "$OBSERVE_CONFIG_DIR/elsewhere"
  ln -s "$OBSERVE_CONFIG_DIR/elsewhere" "$RVD_STATE"
  expect_down state-symlink claude ask 0 '"permissionDecision":"ask"' "$REASON_STOPPED"
  rm -f "$RVD_STATE" "$OBSERVE_CONFIG_DIR/elsewhere"
  # Outside observe mode the marker changes nothing: enforce keeps the
  # unreachable reason, not the stopped one.
  printf '{"guard":{"mode":"enforce"}}' > "$OBSERVE_CONFIG"
  write_rvd_state $'armed\n'
  expect_down state-enforce claude ask 0 '"permissionDecision":"ask"' "$REASON_UNREACHABLE"
  write_rvd_state "restarting $((now + 60))"$'\n'
  expect_down state-enforce-restarting claude ask 0 '"permissionDecision":"ask"' "$REASON_UNREACHABLE"
  rm -f "$RVD_STATE"
  printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"
  expect_observe state-absent claude ''
  printf 'rv-c daemon-down fallback: rvd state marker passed\n'

  # rv observe on (guard.observe = "all"): nothing ever stops. Every class
  # of failure, malformed input included, renders the host's allow wire
  # with a stderr notice and leaves a miss note; a reply that stops is
  # overruled. RV_HOOK_WHEN_DOWN=deny and a stopped-rvd marker change
  # nothing; an organization policy directory turns it off.
  expect_observe_all() {
    local name="$1" host="$2" want_out="$3" notice="$4" input="${5:-}"
    local st started took
    [[ -n "$input" ]] || input='{"tool_name":"Bash","tool_input":{"command":"ls"}}'
    started=$(date +%s%N)
    set +e
    # %b: a variable can't hold a NUL byte, so a case writes it as \0.
    printf '%b' "$input" \
      | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} RV_HOOK_WHEN_DOWN=deny \
        RV_C_ARGV_LOG="$OUT/all-$name.argv" "$PROBE/rv" hook --host "$host" \
        >"$OUT/all-$name.json" 2>"$OUT/all-$name.err"
    st=$?
    set -e
    took=$(( ($(date +%s%N) - started) / 1000000 ))
    if [[ "$st" -ne 0 || -e "$OUT/all-$name.argv" ]] \
      || [[ "$(cat "$OUT/all-$name.json")" != "$want_out" ]] \
      || ! grep -q "$notice" "$OUT/all-$name.err"; then
      printf 'rv-c tests: observe-all %s expected allow wire %s, got exit %s\n' "$name" "$want_out" "$st" >&2
      cat "$OUT/all-$name.json" "$OUT/all-$name.err" >&2
      exit 1
    fi
    if [[ "$took" -gt 6000 ]]; then
      printf 'rv-c tests: observe-all %s took %s ms; it must answer within 6 s\n' "$name" "$took" >&2
      exit 1
    fi
  }
  NOTICE_UNCHECKED='rv is observing: rvd did not answer'
  NOTICE_RAN='rv is observing: rv would have stopped this'
  printf '{"guard":{"observe":"all"}}' > "$OBSERVE_CONFIG"
  write_rvd_state $'armed\n'
  expect_observe_all down-claude claude '' "$NOTICE_UNCHECKED"
  expect_observe_all down-codex codex '' "$NOTICE_UNCHECKED"
  expect_observe_all down-cursor cursor '{"permission":"allow"}' "$NOTICE_UNCHECKED"
  expect_observe_all down-antigravity antigravity '{"decision":"allow"}' "$NOTICE_UNCHECKED"
  expect_observe_all input-nul claude '' "$NOTICE_UNCHECKED" 'a\0b'
  rm -f "$RVD_STATE"
  # Only exactly "all" under guard, read before rvd is asked.
  for config in '{"guard":{"observe":"ALL"}}' '{"guard":{"observe":"all","observe":"all"}}' \
    '{"guard.observe":"all"}' '{"guard":{"observe":true}}' '{"guard":{"observe":"all"},"guard":{}}'; do
    printf '%s' "$config" > "$OBSERVE_CONFIG"
    expect_down observe-all-not claude deny 0 '"permissionDecision":"deny"'
  done
  printf '{"guard":{"observe":"all"}}' > "$OBSERVE_CONFIG"
  mkdir -p "$OBSERVE_MANAGED"
  expect_down observe-all-managed claude deny 0 '"permissionDecision":"deny"'
  rmdir "$OBSERVE_MANAGED"
  chmod 666 "$OBSERVE_CONFIG"
  expect_down observe-all-writable claude deny 0 '"permissionDecision":"deny"'
  chmod 600 "$OBSERVE_CONFIG"
  printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"
  printf 'rv-c observe-all: down, malformed input and config checks passed\n'
  if [[ "$OS" == "Linux" ]]; then
    # Under the opt-in ask, only a miss on the uid-derived socket may step
    # aside. An agent can set XDG_RUNTIME_DIR through project-scoped host
    # config, so a miss anywhere else, an empty or over-long value, is
    # CONNECTION: never proof rvd is absent, so it stops under the default
    # too (review of build 29), and under ask.
    LINUX_DOWN_ENV=("${DOWN_ENV[@]}")
    DOWN_ENV=(XDG_RUNTIME_DIR="$OWNER_RUNTIME")
    expect_observe xdg-owner claude ''
    DOWN_ENV=(XDG_RUNTIME_DIR="$OUT/no-such-runtime-dir")
    expect_down xdg-foreign claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"
    expect_down xdg-foreign-codex codex "" 2 '"decision":"block"' "$REASON_CONNECTION"
    expect_down xdg-foreign-ask codex ask 2 '"decision":"block"' "$REASON_CONNECTION"
    DOWN_ENV=(XDG_RUNTIME_DIR="$OWNER_RUNTIME/")
    expect_down xdg-owner-slash claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"
    DOWN_ENV=(XDG_RUNTIME_DIR=)
    expect_down xdg-empty claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"
    DOWN_ENV=(XDG_RUNTIME_DIR="/tmp/$(printf 'x%.0s' $(seq 1 120))")
    expect_down xdg-too-long claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"

    # Fake sibling rvd: the peer check accepts it, so failures are classified
    # exactly as with the real daemon.
    clang "${CFLAGS[@]}" -o "$PROBE/rvd" "$SRC/tests/fake_rvd.c"
    mkdir -p "$OWNER_RUNTIME/rv"
    # ECONNREFUSED (stale socket file, no listener) on the uid-derived path
    # is an absent daemon.
    "$PROBE/rvd" stale "$OWNER_RUNTIME/rv/evaluate.sock"
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    expect_observe stale-socket claude ''
    # ... but not under an agent-chosen XDG_RUNTIME_DIR.
    mkdir -p "$OUT/foreign-runtime/rv"
    rm -f "$OUT/foreign-runtime/rv/evaluate.sock"
    "$PROBE/rvd" stale "$OUT/foreign-runtime/rv/evaluate.sock"
    DOWN_ENV=(XDG_RUNTIME_DIR="$OUT/foreign-runtime")
    expect_down stale-foreign claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"
    rm -f "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/foreign-runtime/rv/evaluate.sock"

    # rvd in its startup backoff wait: bound and listening, not accepting.
    # connect succeeds into the backlog, the peer check passes, the reply
    # times out: TIMEOUT, never UNREACHABLE, so observe (configured here)
    # must not step aside, and the default stops: a running rvd that does
    # not answer in time is a stop, not "rvd down" (review of build 29).
    "$PROBE/rvd" hold "$OWNER_RUNTIME/rv/evaluate.sock" 20 &
    hold_pid=$!
    for _try in $(seq 1 50); do
      [[ -S "$OWNER_RUNTIME/rv/evaluate.sock" ]] && break
      sleep 0.1
    done
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    expect_down backoff-hold claude "" 0 '"permissionDecision":"deny"' "$REASON_TIMEOUT"
    if grep -q 'observe' "$OUT/down-backoff-hold.err"; then
      printf 'rv-c tests: a bound but not yet accepting rvd must not take the observe path\n' >&2
      exit 1
    fi
    kill "$hold_pid" 2>/dev/null || true
    wait "$hold_pid" 2>/dev/null || true
    rm -f "$OWNER_RUNTIME/rv/evaluate.sock"

    # Post-send drop: a verified daemon reads the whole request and closes
    # without replying (rvd drains in-flight requests on shutdown, which an
    # agent can trigger). That is never an absent daemon: it stops under the
    # default too.
    rm -f "$OUT/drop.record"
    "$PROBE/rvd" drop "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/drop.record" &
    drop_pid=$!
    for _try in $(seq 1 50); do
      [[ -S "$OWNER_RUNTIME/rv/evaluate.sock" ]] && break
      sleep 0.1
    done
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    expect_down post-send-drop claude "" 0 '"permissionDecision":"deny"' "$REASON_CONNECTION"
    if ! wait "$drop_pid" || [[ ! -s "$OUT/drop.record" ]] || [[ "$(cat "$OUT/drop.record")" -le 4 ]]; then
      printf 'rv-c tests: post-send drop must reach the fake daemon with a whole request\n' >&2
      exit 1
    fi
    if grep -q 'observe' "$OUT/down-post-send-drop.err"; then
      printf 'rv-c tests: post-send drop must not take the observe path\n' >&2
      exit 1
    fi
    # A daemon that fails the peer check and is gone by the retry: the
    # retry's ENOENT does not prove absence after a live (if unverified)
    # daemon answered, so the untrusted deny stands.
    cp "$PROBE/rvd" "$OUT/not-the-sibling"
    "$OUT/not-the-sibling" drop "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/untrusted.record" &
    untrusted_pid=$!
    for _try in $(seq 1 50); do
      [[ -S "$OWNER_RUNTIME/rv/evaluate.sock" ]] && break
      sleep 0.1
    done
    expect_down untrusted-then-gone claude "" 0 '"permissionDecision":"deny"' "$REASON_REJECTED"
    wait "$untrusted_pid" || true
    if [[ -e "$OUT/untrusted.record" ]]; then
      printf 'rv-c tests: hook sent request bytes to an unverified daemon\n' >&2
      exit 1
    fi
    # The same under an agent-chosen XDG_RUNTIME_DIR, where the retry's miss
    # is CONNECTION (a down rvd, which runs by default): the impostor seen
    # on the first attempt keeps the untrusted deny.
    mkdir -p "$OUT/foreign-untrusted/rv"
    rm -f "$OUT/foreign-untrusted/rv/evaluate.sock"
    "$OUT/not-the-sibling" drop "$OUT/foreign-untrusted/rv/evaluate.sock" "$OUT/untrusted-foreign.record" &
    untrusted_pid=$!
    for _try in $(seq 1 50); do
      [[ -S "$OUT/foreign-untrusted/rv/evaluate.sock" ]] && break
      sleep 0.1
    done
    DOWN_ENV=(XDG_RUNTIME_DIR="$OUT/foreign-untrusted")
    expect_down untrusted-then-gone-foreign claude "" 0 '"permissionDecision":"deny"' "$REASON_REJECTED"
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    wait "$untrusted_pid" || true
    if [[ -e "$OUT/untrusted-foreign.record" ]]; then
      printf 'rv-c tests: hook sent request bytes to an unverified daemon\n' >&2
      exit 1
    fi
    # rv observe on with a live rvd: a stop it sends is overruled, an allow
    # passes untouched, and a hung or dropping rvd runs the call within the
    # short observe budget.
    printf '{"guard":{"observe":"all"}}' > "$OBSERVE_CONFIG"
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    start_fake() {
      rm -f "$OWNER_RUNTIME/rv/evaluate.sock"
      "$PROBE/rvd" "$@" &
      fake_pid=$!
      for _try in $(seq 1 50); do
        [[ -S "$OWNER_RUNTIME/rv/evaluate.sock" ]] && break
        sleep 0.1
      done
    }
    start_fake deny "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/all-deny.record"
    expect_observe_all rvd-deny claude '' "$NOTICE_RAN"
    wait "$fake_pid" || true
    # rv doctor's proof call (top-level rv_proof) is checked as guarding:
    # the stop rvd sends comes back as a stop, so doctor still proves hooks.
    start_fake deny "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/all-proof.record"
    set +e
    printf '{"rv_proof":"%064d","tool_name":"Bash","tool_input":{"command":"rm -rf ~"}}' 0 \
      | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} "$PROBE/rv" hook --host claude >"$OUT/all-proof.json" 2>/dev/null
    set -e
    wait "$fake_pid" || true
    if ! grep -q 'RVD-DENY-MARKER' "$OUT/all-proof.json"; then
      printf 'rv-c tests: observe-all must leave a doctor proof stop as a stop\n' >&2
      cat "$OUT/all-proof.json" >&2
      exit 1
    fi
    start_fake answer "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/all-answer.record"
    set +e
    printf '{"tool_name":"Bash","tool_input":{"command":"ls"}}' \
      | env ${DOWN_ENV[@]+"${DOWN_ENV[@]}"} "$PROBE/rv" hook --host claude >"$OUT/all-answer.json" 2>/dev/null
    set -e
    wait "$fake_pid" || true
    if [[ "$(cat "$OUT/all-answer.json")" != "RVD-ANSWER-MARKER" ]]; then
      printf 'rv-c tests: observe-all must pass an allow reply through untouched\n' >&2
      cat "$OUT/all-answer.json" >&2
      exit 1
    fi
    start_fake hold "$OWNER_RUNTIME/rv/evaluate.sock" 20
    expect_observe_all rvd-hung claude '' "$NOTICE_UNCHECKED"
    kill "$fake_pid" 2>/dev/null || true
    wait "$fake_pid" 2>/dev/null || true
    start_fake drop "$OWNER_RUNTIME/rv/evaluate.sock" "$OUT/all-drop.record"
    expect_observe_all rvd-drop codex '' "$NOTICE_UNCHECKED"
    wait "$fake_pid" || true
    rm -f "$OWNER_RUNTIME/rv/evaluate.sock"
    if ! grep -q '"reason":"rv.observe/ran"' "$MISS_NOTES" 2>/dev/null; then
      printf 'rv-c tests: observe-all must note an overruled stop\n' >&2
      exit 1
    fi
    printf '{"guard":{"mode":"observe"}}' > "$OBSERVE_CONFIG"
    printf 'rv-c observe-all: live rvd deny, allow, hang and drop passed\n'

    rm -f "$PROBE/rvd" "$OUT/not-the-sibling"
    DOWN_ENV=("${LINUX_DOWN_ENV[@]}")
    printf 'rv-c daemon-down fallback: Linux socket classification passed\n'
  fi
  rm -f "$OBSERVE_CONFIG"
  printf 'rv-c daemon-down fallback: observe rendering passed\n'
fi

# The hook-local door (local_eval.h). Fake evaluators stand in for
# rv-hook-local; FAKE_LOG records what each was given.
LOCAL="$OUT/local-door"
rm -rf "$LOCAL"
mkdir -p "$LOCAL"
for mode in final quiet escalate hang crash garbage wrong-id; do
  clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
    -DFAKE_MODE="\"$mode\"" -DFAKE_LOG="\"$LOCAL/$mode.log\"" \
    -o "$LOCAL/fake-$mode" "$SRC/tests/fake_evaluator.c"
done
clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -o "$OUT/local_eval_test" \
  "$SRC/tests/local_eval_test.c" \
  "$SRC/local_eval.c"
"$OUT/local_eval_test" "$LOCAL/fake-final" "$LOCAL/fake-escalate" "$LOCAL/fake-hang" \
  "$LOCAL/fake-crash" "$LOCAL/fake-garbage" "$LOCAL/final.log"

# An rv whose peer trust is pinned to "no manifest" (sibling pinning), so
# the operator's installed /Library manifest never decides these cases.
clang "${CFLAGS[@]}" "${CLANG_OS_FLAGS[@]}" \
  -I "$SRC" \
  -DRV_HOOK_OBSERVE_CONFIG_PATH="\"$OBSERVE_CONFIG\"" \
  -DRV_HOOK_MANAGED_POLICY_DIR="\"$OBSERVE_MANAGED\"" \
  -DRV_HOOK_USER_RUNTIME_ROOT="\"$RUNTIME_ROOT\"" \
  -DRV_HOOK_RVD_STATE_PATH="\"$RVD_STATE\"" \
  -DRV_MANIFEST_PATH="\"$LOCAL/no-manifest.json\"" \
  -DRV_MACH_SERVICE="\"dev.rv.rvc-test.local-door-unregistered\"" \
  -o "$LOCAL/rv" \
  "$SRC/json_escape.c" \
  "$SRC/json_reply.c" \
  "$SRC/daemon_trust.c" \
  "$SRC/hook_fallback.c" \
  "$SRC/observe_gate.c" \
  "$SRC/rvd_state.c" \
  "$SRC/local_eval.c" \
  "$SRC/rv.c"
PASSWD_HOME="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
LOCAL_INPUT='{"tool_name":"Bash","tool_input":{"command":"ls"}}'

# run_local <case> <evaluator binary | script> [rvd mode]: a dir holding rv
# and that evaluator as its sibling, run under a hostile environment the
# evaluator must never see. The door runs only after rvd failed to answer;
# without an rvd mode no rvd is reachable (Linux: no socket on the
# uid-derived path; Darwin: this rv asks an unregistered Mach service, so a
# live dev.rv.evaluate is never sent a test call). An rvd mode (Linux only)
# starts fake_rvd with it on the uid-derived socket: "answer", "skew", "drop", or
# "untrusted" (a drop daemon outside rv's dir, which the peer check refuses).
ADAPTER=()
run_local() {
  local name="$1" evaluator="$2" rvd_mode="${3:-}" dir="$LOCAL/case-$1" rvd_pid=""
  rm -rf "$dir"
  mkdir -p "$dir"
  cp "$LOCAL/rv" "$dir/rv"
  if [[ "$evaluator" == "script" ]]; then
    # A well-formed final for this very request: only peer trust stops it.
    cat > "$dir/rv-hook-local" <<'SH'
#!/bin/sh
cat >/dev/null
printf 'rv-hook-local/1 final\n{"id":"%s","protocol":"rv.ipc.v1","result":{"hookEvaluate":{"exitCode":0,"serviceSemver":"1.0.0","stdout":"LOCAL-FINAL-MARKER\\n","via":"xpc"}}}' "$4"
SH
    chmod 755 "$dir/rv-hook-local"
  else
    cp "$evaluator" "$dir/rv-hook-local"
    # macOS can hold a fresh binary's first launch past the door's one second
    # while it scans it. The cases that need an answer launch the copy once
    # first, and drop the log so it can only come from the real call.
    case "${evaluator##*/fake-}" in
      final | quiet)
        "$dir/rv-hook-local" </dev/null >/dev/null
        rm -f "$LOCAL/${evaluator##*/fake-}.log"
        ;;
    esac
  fi
  if [[ -n "$rvd_mode" ]]; then
    local daemon="$dir/rvd" mode="$rvd_mode"
    if [[ "$rvd_mode" == "untrusted" ]]; then
      daemon="$LOCAL/not-the-sibling-$name"
      mode=drop
    fi
    cp "$LOCAL/fake-rvd" "$daemon"
    mkdir -p "$OWNER_RUNTIME/rv"
    rm -f "$OWNER_RUNTIME/rv/evaluate.sock" "$LOCAL/$name.rvd-record"
    "$daemon" "$mode" "$OWNER_RUNTIME/rv/evaluate.sock" "$LOCAL/$name.rvd-record" &
    rvd_pid=$!
    for _try in $(seq 1 50); do
      [[ -S "$OWNER_RUNTIME/rv/evaluate.sock" ]] && break
      sleep 0.1
    done
  fi
  set +e
  printf '%s' "$LOCAL_INPUT" \
    | env -u XDG_RUNTIME_DIR HOME=/rv-evil-home USER=evil RV_GUARD_MODE=observe \
      RV_EVIL_MARKER=1 RV_HOOK_WHEN_DOWN=deny \
      "$dir/rv" hook --host claude ${ADAPTER[@]+"${ADAPTER[@]}"} >"$LOCAL/$name.out" 2>"$LOCAL/$name.err"
  LOCAL_STATUS=$?
  set -e
  if [[ -n "$rvd_pid" ]]; then
    kill "$rvd_pid" 2>/dev/null || true
    wait "$rvd_pid" 2>/dev/null || true
    rm -f "$OWNER_RUNTIME/rv/evaluate.sock"
  fi
}

# A local final is delivered as rvd's reply would be when rvd is down,
# from a sanitized call.
run_local final "$LOCAL/fake-final"
if [[ "$LOCAL_STATUS" -ne 0 || "$(cat "$LOCAL/final.out")" != "LOCAL-FINAL-MARKER" ]]; then
  printf 'rv-c tests: local final must be delivered (exit %s)\n' "$LOCAL_STATUS" >&2
  cat "$LOCAL/final.out" "$LOCAL/final.err" >&2
  exit 1
fi
python3 - "$LOCAL/final.log" "$PASSWD_HOME" "$(id -un)" "$LOCAL_INPUT" <<'PY'
import re
import sys

log, home, user, stdin = sys.argv[1:5]
lines = open(log, encoding="utf-8").read().split("\n")
args = [l[4:] for l in lines if l.startswith("arg=")]
# Darwin's libSystem adds __CF_USER_TEXT_ENCODING to every new process.
env = sorted(l[4:] for l in lines
             if l.startswith("env=") and not l.startswith("env=__CF_USER_TEXT_ENCODING="))
assert len(args) == 4 and args[:3] == ["--host", "claude", "--request-id"], args
assert re.fullmatch(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", args[3], re.I), args
want = sorted(["HOME=" + home, "USER=" + user, "LOGNAME=" + user, "PATH=/usr/bin:/bin:/usr/sbin:/sbin"])
assert env == want, ("evaluator environment must be the passwd identity only", env)
assert "cwd=/" in lines, lines
assert ("stdin=" + stdin) in lines, ("evaluator must receive the exact hook stdin", lines)
PY

# Anything but a valid final reply to this request falls through to rvd's
# fallback (here no reachable or trusted daemon, so the
# RV_HOOK_WHEN_DOWN=deny wire naming the daemon) and never delivers what
# the evaluator printed.
FALL_THROUGH=(escalate hang crash garbage wrong-id untrusted)
for name in "${FALL_THROUGH[@]}"; do
  if [[ "$name" == "untrusted" ]]; then
    run_local untrusted script
  else
    run_local "$name" "$LOCAL/fake-$name"
  fi
  if grep -q 'LOCAL-FINAL-MARKER' "$LOCAL/$name.out"; then
    printf 'rv-c tests: local %s must not deliver the evaluator output\n' "$name" >&2
    exit 1
  fi
  if ! check_deny claude "$LOCAL/$name.out" "$LOCAL/$name.err" "$LOCAL_STATUS" "$REASON_UNREACHABLE" 2>/dev/null \
    && ! check_deny claude "$LOCAL/$name.out" "$LOCAL/$name.err" "$LOCAL_STATUS" "$REASON_REJECTED" 2>/dev/null \
    && ! check_deny claude "$LOCAL/$name.out" "$LOCAL/$name.err" "$LOCAL_STATUS" "$REASON_CONNECTION" 2>/dev/null; then
    printf 'rv-c tests: local %s must fall through to the rvd path\n' "$name" >&2
    cat "$LOCAL/$name.out" "$LOCAL/$name.err" >&2
    exit 1
  fi
done
printf 'rv-c hook-local door: final, sanitized call, and escalate/hang/crash/garbage/wrong-id/untrusted fall-through passed\n'

# --adapter (Claude's hook command): a plain allow ends in rv and starts no
# Python; anything else becomes the adapter, with the host's own input on
# stdin, rv's exit code as its argument and rv's output on fd 3.
cat > "$LOCAL/adapter.py" <<'PY'
import os
import sys

answer = "none"
if sys.argv[1:2] == ["--answered"]:
    with os.fdopen(3, "rb") as held:
        answer = held.read().decode()
print("ADAPTER", sys.argv[1:], sys.stdin.read(), answer.strip(), sys.flags.isolated, sys.flags.no_site)
PY
ADAPTER=(--adapter "$(command -v python3)" "$LOCAL/adapter.py")
expect_adapter() {
  local name="$1" want="$2"
  if [[ "$LOCAL_STATUS" -ne 0 || "$(cat "$LOCAL/$name.out")" != "$want" ]]; then
    printf 'rv-c tests: --adapter %s: want [%s], got exit %s:\n' "$name" "$want" "$LOCAL_STATUS" >&2
    cat "$LOCAL/$name.out" "$LOCAL/$name.err" >&2
    exit 1
  fi
}
run_local adapter-allow "$LOCAL/fake-quiet"
expect_adapter adapter-allow ""
run_local adapter-says "$LOCAL/fake-final"
expect_adapter adapter-says "ADAPTER ['--answered', '0'] $LOCAL_INPUT LOCAL-FINAL-MARKER 1 1"
PLAIN_INPUT="$LOCAL_INPUT"
# Input the adapter refuses (a repeated key, a non-object) reaches it even
# when rv would allow: an allow is rv's alone only for input both read alike.
for LOCAL_INPUT in '{"tool_name":"Bash","tool_name":"Bash"}' '[]' '{"a":NaN}'; do
  run_local adapter-odd "$LOCAL/fake-quiet"
  if ! grep -q '^ADAPTER ' "$LOCAL/adapter-odd.out"; then
    printf 'rv-c tests: --adapter must hand over odd input %s\n' "$LOCAL_INPUT" >&2
    exit 1
  fi
done
# The session hello is the adapter's own, with no answer from rv.
LOCAL_INPUT='{"hook_event_name":"SessionStart"}'
run_local adapter-hello "$LOCAL/fake-final"
expect_adapter adapter-hello "ADAPTER [] $LOCAL_INPUT none 1 1"
LOCAL_INPUT="$PLAIN_INPUT"
# A deny from rv itself keeps its exit code and reaches the adapter whole.
run_local adapter-down "$LOCAL/fake-garbage"
if ! grep -q "^ADAPTER \['--answered', '[0-9]*'\].*deny" "$LOCAL/adapter-down.out"; then
  printf 'rv-c tests: --adapter must hand a deny over\n' >&2
  cat "$LOCAL/adapter-down.out" "$LOCAL/adapter-down.err" >&2
  exit 1
fi
# An interpreter that cannot start is a failure, never a silent allow.
ADAPTER=(--adapter "$LOCAL/no-such-python" "$LOCAL/adapter.py")
run_local adapter-missing "$LOCAL/fake-final"
if [[ "$LOCAL_STATUS" -eq 0 ]]; then
  printf 'rv-c tests: --adapter with no interpreter must not exit 0\n' >&2
  exit 1
fi
ADAPTER=()
printf 'rv-c --adapter: allow stays in rv; output, odd input, hello and a deny reach the adapter; no interpreter fails\n'

if [[ "$OS" == "Linux" ]]; then
  clang "${CFLAGS[@]}" -o "$LOCAL/fake-rvd" "$SRC/tests/fake_rvd.c"
  # rvd answered: its reply is delivered and the evaluator never runs.
  rm -f "$LOCAL/final.log"
  run_local rvd-answers "$LOCAL/fake-final" answer
  if [[ "$LOCAL_STATUS" -ne 0 || "$(cat "$LOCAL/rvd-answers.out")" != "RVD-ANSWER-MARKER" ]]; then
    printf 'rv-c tests: a live rvd answer must be delivered (exit %s)\n' "$LOCAL_STATUS" >&2
    cat "$LOCAL/rvd-answers.out" "$LOCAL/rvd-answers.err" >&2
    exit 1
  fi
  if [[ -e "$LOCAL/final.log" ]]; then
    printf 'rv-c tests: the hook-local door must not run when rvd answers\n' >&2
    exit 1
  fi
  # A trusted rvd of another major version, answering this very request: its
  # allow is refused as a reply rv can't read, and the door never runs.
  run_local rvd-skew "$LOCAL/fake-final" skew
  if [[ ! -s "$LOCAL/rvd-skew.rvd-record" || -e "$LOCAL/final.log" ]] \
    || ! check_deny claude "$LOCAL/rvd-skew.out" "$LOCAL/rvd-skew.err" "$LOCAL_STATUS" "$REASON_PROTOCOL"; then
    printf 'rv-c tests: an rvd of another major version must be refused (exit %s)\n' "$LOCAL_STATUS" >&2
    cat "$LOCAL/rvd-skew.out" "$LOCAL/rvd-skew.err" >&2
    exit 1
  fi
  # rvd took the request and dropped it (CONNECTION): the door decides.
  run_local rvd-drops "$LOCAL/fake-final" drop
  if [[ "$LOCAL_STATUS" -ne 0 || "$(cat "$LOCAL/rvd-drops.out")" != "LOCAL-FINAL-MARKER" ]]; then
    printf 'rv-c tests: the door must answer when rvd drops the call (exit %s)\n' "$LOCAL_STATUS" >&2
    cat "$LOCAL/rvd-drops.out" "$LOCAL/rvd-drops.err" >&2
    exit 1
  fi
  # Something answered as rvd and failed the peer check (UNTRUSTED): never
  # softened by the door; the evaluator never runs.
  rm -f "$LOCAL/final.log"
  run_local rvd-untrusted "$LOCAL/fake-final" untrusted
  if grep -q 'LOCAL-FINAL-MARKER' "$LOCAL/rvd-untrusted.out" || [[ -e "$LOCAL/final.log" ]]; then
    printf 'rv-c tests: an untrusted rvd must not reach the hook-local door\n' >&2
    exit 1
  fi
  if ! check_deny claude "$LOCAL/rvd-untrusted.out" "$LOCAL/rvd-untrusted.err" "$LOCAL_STATUS" "$REASON_REJECTED"; then
    printf 'rv-c tests: an untrusted rvd must keep its deny\n' >&2
    exit 1
  fi
  printf 'rv-c hook-local door: only after rvd fails (answer, skew, drop, untrusted) passed\n'
fi

printf 'rv-c hook fallback boundary: %s host denial cases, no-daemon causes, and oversized input passed\n' "$host_count"

# The Linux agent cage and Firecracker's on this machine's kernel (they skip
# below Landlock ABI 4).
if [[ "$OS" == "Linux" ]]; then
  CC=clang "$SRC/tests/agent_cage_test.sh" "$OUT"
  CC=clang "$SRC/tests/vmm_cage_test.sh" "$OUT"
fi
