#!/usr/bin/env bash
# rv inside Pi, end to end, with no API key and no Swift.
#
# Installs the pinned Pi (@earendil-works/pi-coding-agent) into a temp dir,
# points a custom OpenAI-compatible provider at a local stub model
# (Tests/PiE2E/stub-model.mjs), installs rv's Pi package into a temp
# PI_CODING_AGENT_DIR wired to a fake `rv` (Tests/PiE2E/fake-rv), and runs
# `pi --mode json` three times:
#   blocked     the model asks for `rm -rf ~/.config/rv`; rv denies; nothing
#               is deleted and Pi hands the model rv's reason
#   allowed     the model asks for `ls`; rv allows; the listing reaches the model
#   rv-missing  rv's binary is gone; the same `ls` is blocked (fail closed)
#
# Needs node >= 20 and npm (registry reachable, or RV_PI_E2E_PI_DIR naming a
# dir where the pinned Pi is already installed). Never touches the real HOME:
# Pi runs under env -i with a temp HOME. Well under a minute after npm.
#
#   Scripts/pi-e2e.sh            run every case
#   RV_PI_E2E_KEEP=1 ...         keep the temp dir for a look afterwards
#   RV_PI_EXTENSION_SOURCE=path  test this rv Pi package source instead
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
HERE="$ROOT/Tests/PiE2E"
PI_PACKAGE="@earendil-works/pi-coding-agent"
PI_VERSION="${RV_PI_E2E_VERSION:-1.9.1}"
PI_TIMEOUT="${RV_PI_E2E_TIMEOUT:-60}"

fail() {
  printf 'pi-e2e: %s\n' "$*" >&2
  exit 1
}

command -v node >/dev/null 2>&1 || fail "node is required"
command -v npm >/dev/null 2>&1 || fail "npm is required"
node_major="$(node -p 'process.versions.node.split(".")[0]')"
[ "$node_major" -ge 20 ] || fail "node >= 20 is required (found $(node --version))"
NODE_DIR="$(dirname "$(command -v node)")"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/rv-pi-e2e.XXXXXX")"
STUB_PID=''
cleanup() {
  if [ -n "$STUB_PID" ]; then kill "$STUB_PID" 2>/dev/null || true; fi
  if [ "${RV_PI_E2E_KEEP:-0}" = 1 ]; then
    printf 'pi-e2e: kept %s\n' "$WORK" >&2
  else
    rm -rf "$WORK"
  fi
}
trap cleanup EXIT

# The rv Pi package source. Lane B moves the single-file template into a
# package (index.ts + package.json); take the package when it is there.
find_extension_source() {
  if [ -n "${RV_PI_EXTENSION_SOURCE:-}" ]; then
    printf '%s\n' "$RV_PI_EXTENSION_SOURCE"
    return
  fi
  local candidate
  for candidate in \
    "$ROOT"/Sources/*/Resources/pi/rv-pi-index.ts.tmpl \
    "$ROOT"/Sources/*/Resources/pi/index.ts.tmpl \
    "$ROOT"/Sources/*/Resources/pi/index.ts \
    "$ROOT"/Sources/*/Resources/hosts/pi/index.ts.tmpl \
    "$ROOT"/Sources/*/Resources/hosts/pi/index.ts \
    "$ROOT"/Sources/RVHooks/Resources/hosts/rv-guard.ts.tmpl; do
    if [ -f "$candidate" ]; then
      printf '%s\n' "$candidate"
      return
    fi
  done
  fail "no rv Pi package source found (set RV_PI_EXTENSION_SOURCE)"
}
EXTENSION_SOURCE="$(find_extension_source)"

# --- Pi, pinned -------------------------------------------------------------
if [ -n "${RV_PI_E2E_PI_DIR:-}" ]; then
  PI_DIR="$RV_PI_E2E_PI_DIR"
else
  PI_DIR="$WORK/pi"
  mkdir -p "$PI_DIR"
  printf '{"name":"rv-pi-e2e","private":true}\n' > "$PI_DIR/package.json"
  started=$(date +%s)
  (cd "$PI_DIR" && npm install --no-audit --no-fund --loglevel=error "$PI_PACKAGE@$PI_VERSION" >/dev/null) \
    || fail "npm install $PI_PACKAGE@$PI_VERSION failed"
  printf 'pi-e2e: installed %s@%s [%ss]\n' "$PI_PACKAGE" "$PI_VERSION" "$(( $(date +%s) - started ))"
fi
PI_BIN="$PI_DIR/node_modules/.bin/pi"
[ -x "$PI_BIN" ] || fail "no pi binary at $PI_BIN"
installed="$(node -p "require('$PI_DIR/node_modules/$PI_PACKAGE/package.json').version")"
[ "$installed" = "$PI_VERSION" ] || fail "expected Pi $PI_VERSION, found $installed"

# --- Stub model --------------------------------------------------------------
REQUESTS="$WORK/requests.jsonl"
node "$HERE/stub-model.mjs" "$WORK/port" "$REQUESTS" &
STUB_PID=$!
for _ in $(seq 1 50); do
  [ -s "$WORK/port" ] && break
  sleep 0.1
done
[ -s "$WORK/port" ] || fail "the stub model did not start"
PORT="$(cat "$WORK/port")"

# --- One case ------------------------------------------------------------
# install_agent_dir <dir> <rv binary path>
install_agent_dir() {
  local agent="$1" rv="$2" pkg="$1/extensions/rv"
  mkdir -p "$pkg"
  cat > "$agent/models.json" <<JSON
{"providers":{"rvstub":{"baseUrl":"http://127.0.0.1:$PORT/v1","api":"openai-completions","apiKey":"stub-key","models":[{"id":"stub-model","name":"rv e2e stub"}]}}}
JSON
  # Pi's own settings: no project trust prompt, nothing fetched.
  printf '{"defaultProjectTrust":"never"}\n' > "$agent/settings.json"
  # The package as rv installs it on a Mac: index.ts with the rv binary baked
  # in, the shipped package.json, rv-context.json saying host mode.
  local rv_escaped
  rv_escaped="$(printf '%s' "$rv" | sed 's/[&#\\]/\\&/g')"
  sed "s#__RV_BINARY__#$rv_escaped#g" "$EXTENSION_SOURCE" > "$pkg/index.ts"
  if grep -Eq '__RV_[A-Z_]+__' "$pkg/index.ts"; then
    fail "$(basename "$EXTENSION_SOURCE") has placeholders this test does not fill: $(grep -Eo '__RV_[A-Z_]+__' "$pkg/index.ts" | sort -u | tr '\n' ' ')"
  fi
  local manifest
  for manifest in "$(dirname "$EXTENSION_SOURCE")"/{rv-pi-package,package}.json \
    "$ROOT"/Sources/RVDomain/Resources/pi/rv-pi-package.json; do
    if [ -f "$manifest" ]; then break; fi
  done
  cp "$manifest" "$pkg/package.json" || fail "no rv Pi manifest found"
  node -e 'require("fs").writeFileSync(process.argv[1], JSON.stringify({mode: "host", rvBinary: process.argv[2]}) + "\n")' \
    "$pkg/rv-context.json" "$rv"
}

# run_case <name> <rv binary path> <command> <check> [marker]
run_case() {
  local name="$1" rv="$2" command="$3" check="$4" marker="${5:-}"
  local dir="$WORK/$name"
  local home="$dir/home" agent="$dir/agent" project="$dir/project"
  mkdir -p "$home/.config/rv" "$project"
  printf 'keep\n' > "$home/.config/rv/canary"
  [ -z "$marker" ] || printf 'hello\n' > "$project/$marker"
  install_agent_dir "$agent" "$rv"
  : > "$REQUESTS"
  : > "$dir/hook.jsonl"

  local started status=0
  started=$(date +%s)
  (cd "$project" && env -i \
    PATH="$NODE_DIR:/usr/bin:/bin" \
    HOME="$home" \
    TMPDIR="$dir" \
    TERM=dumb \
    NO_COLOR=1 \
    PI_OFFLINE=1 \
    PI_CODING_AGENT_DIR="$agent" \
    RV_E2E_HOOK_LOG="$dir/hook.jsonl" \
    timeout "$PI_TIMEOUT" "$PI_BIN" --mode json --provider rvstub --model stub-model "RUN: $command" \
    > "$dir/events.jsonl" 2> "$dir/stderr.txt" < /dev/null) || status=$?
  if [ "$status" -ne 0 ]; then
    sed 's/^/  stderr: /' "$dir/stderr.txt" >&2 || true
    fail "$name: pi exited $status"
  fi
  if ! node "$HERE/assert-run.mjs" "$check" "$dir/events.jsonl" "$dir/hook.jsonl" "$REQUESTS" "$command" "$marker"; then
    sed 's/^/  stderr: /' "$dir/stderr.txt" >&2 || true
    fail "$name: checks failed (RV_PI_E2E_KEEP=1 keeps $dir)"
  fi
  [ -f "$home/.config/rv/canary" ] || fail "$name: ~/.config/rv/canary was deleted"
  printf '✓ %s [%ss]\n' "$name" "$(( $(date +%s) - started ))"
}

printf 'pi-e2e: Pi %s, rv package from %s\n' "$PI_VERSION" "${EXTENSION_SOURCE#"$ROOT"/}"
run_case blocked "$HERE/fake-rv" 'rm -rf ~/.config/rv' blocked
run_case allowed "$HERE/fake-rv" 'ls' allowed marker-file.txt
run_case rv-missing "$WORK/no-such-rv" 'ls' rv-missing marker-file.txt
printf 'pi-e2e: all cases passed\n'
