#!/usr/bin/env bash
# Scripts/gate.sh — preflight + filtered swift test via Scripts/swift-6.4.
# Explicit filter wins. Else infer from git-changed Sources/Tests modules;
# a changed Sources module also selects every *Tests target that depends on
# it transitively (from the Package.swift graph). Package.swift → every
# *Tests. Never unfiltered full suite by default.
# Compatible with macOS /bin/bash 3.2 (no mapfile).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PREFLIGHT="$ROOT/Scripts/preflight.sh"
SWIFT_WRAP="$ROOT/Scripts/swift-6.4"
QUIET=0
JSON=0
EXPLICIT=0
FILTERS=""
RUN_C_UNITS=0
RUN_GUEST_RELAY_UNITS=0
RUN_MICROVM_PACKAGE=0

usage() {
  cat <<'EOF'
Usage: Scripts/gate.sh [--quiet | --json] [--filter NAME] [FilterName ...]

  --quiet           Pass --quiet to preflight; less gate chatter
  --json            Only JSON lines on stdout: one per preflight check, one
                    per test stage (failed tests with file:line, skips,
                    compile errors), the proof rows this branch touches
                    (not run), then {"verdict": ...}. Logs go to a temp dir
                    named in each record. See Scripts/gate-report.py.
  --filter NAME     Explicit swift test --filter (repeatable / also positional)
  FilterName        Same as --filter (e.g. RVEngineTests)

With no filters: infer from git changes under Sources/ and Tests/.
A changed Sources module selects its own *Tests plus every *Tests target
that depends on it transitively (reverse dependents, read from
`swift package dump-package`). If Package.swift changed, run every *Tests. If nothing maps (or an empty --filter was given),
exit 2 — never exit 0 after preflight alone with zero tests.
EOF
}

add_filter() {
  local name="$1"
  [[ -z "$name" ]] && return
  case " $FILTERS " in
    *" $name "*) ;;
    *) FILTERS="${FILTERS:+$FILTERS }$name" ;;
  esac
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --quiet)
      QUIET=1
      shift
      ;;
    --json)
      JSON=1
      QUIET=1
      shift
      ;;
    --filter)
      shift
      [[ $# -gt 0 ]] || { printf "gate: --filter needs a name\n" >&2; exit 2; }
      add_filter "$1"
      EXPLICIT=1
      shift
      ;;
    --)
      shift
      break
      ;;
    -*)
      printf "gate: unknown option %s\n" "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      add_filter "$1"
      EXPLICIT=1
      shift
      ;;
  esac
done

while [[ $# -gt 0 ]]; do
  add_filter "$1"
  EXPLICIT=1
  shift
done

if [[ ! -x "$SWIFT_WRAP" ]]; then
  printf "gate: missing executable %s\n" "$SWIFT_WRAP" >&2
  exit 1
fi
if [[ ! -x "$PREFLIGHT" ]]; then
  printf "gate: missing executable %s\n" "$PREFLIGHT" >&2
  exit 1
fi

REPORT="$ROOT/Scripts/gate-report.py"
if [[ "$JSON" -eq 1 ]]; then
  LOGS="$(mktemp -d "${TMPDIR:-/tmp}/rv-gate.XXXXXX")"
  RECORDS="$LOGS/records.jsonl"
  : >"$RECORDS"
fi

# --json: print a record and keep it for the verdict.
record() { tee -a "$RECORDS"; }

# --json: a stage that did not run, then the verdict line; exits with $1.
json_finish() {
  local code="$1"
  python3 "$REPORT" proofs origin/main | record
  if ! python3 "$REPORT" verdict "$RECORDS" && [[ "$code" -eq 0 ]]; then
    code=1
  fi
  exit "$code"
}

not_run() { # stage why
  python3 -c 'import json,sys; print(json.dumps({"stage": sys.argv[1], "status": "NOT-RUN", "why": sys.argv[2]}))' "$1" "$2" | record
}

if [[ "$JSON" -eq 1 ]]; then
  if ! "$PREFLIGHT" --json | record; then  # pipefail: preflight's own status
    not_run swift-test "preflight failed; fix it first"
    json_finish 1
  fi
elif [[ "$QUIET" -eq 1 ]]; then
  "$PREFLIGHT" --quiet
else
  "$PREFLIGHT"
fi

# Print every test target whose transitive target dependencies include one
# of the given Sources modules, one per line. Reads the evaluated manifest
# so platform-conditional targets match this host.
reverse_dependent_tests() {
  local manifest
  manifest="$("$SWIFT_WRAP" package dump-package 2>/dev/null)" || return 1
  printf '%s' "$manifest" | python3 -c '
import json, sys
changed = set(sys.argv[1:])
targets = json.load(sys.stdin)["targets"]
deps = {}
for target in targets:
    names = []
    for dep in target.get("dependencies", []):
        for kind in ("target", "byName"):
            if kind in dep:
                names.append(dep[kind][0])
    deps[target["name"]] = names
def closure(name, seen):
    for dep in deps.get(name, []):
        if dep not in seen:
            seen.add(dep)
            closure(dep, seen)
    return seen
for target in targets:
    if target.get("type") == "test" and closure(target["name"], set()) & changed:
        print(target["name"])
' "$@"
}

infer_filters() {
  local files f base m t package_touched=0 changed_modules=""
  files="$(
    {
      git diff --name-only origin/main...HEAD 2>/dev/null || true
      git diff --name-only HEAD 2>/dev/null || true
      git diff --name-only --cached 2>/dev/null || true
      git ls-files --others --exclude-standard 2>/dev/null || true
    } | sort -u
  )"

  while IFS= read -r f; do
    [[ -z "$f" ]] && continue
    case "$f" in
      Package.swift)
        package_touched=1
        ;;
      # That package needs macOS. On Linux its core is built and tested here.
      Packages/rv-microvm/*)
        if [[ "$(uname -s)" == Darwin ]]; then
          RUN_MICROVM_PACKAGE=1
        else
          add_filter "RVBoxHostTests"
          add_filter "RVFirecrackerTests"
        fi
        ;;
      Sources/*|Tests/*)
        case "$f" in
          Sources/*/*|Tests/*/*) ;;
          *) continue ;;
        esac
        # Compiled into Packages/rv-microvm too, through a symlink. That
        # package imports Darwin, so it only builds on macOS.
        if [[ "$f" == Sources/RVIsolation/ProtectedWorkspacePaths.swift || "$f" == Sources/RVBoxHost/* || "$f" == Tests/RVBoxHostTests/* ]]; then
          if [[ "$(uname -s)" == Darwin ]]; then
            RUN_MICROVM_PACKAGE=1
          elif [[ "$QUIET" -eq 0 ]]; then
            printf "gate: skipping Packages/rv-microvm tests for %s (macOS only)\n" "$f" >&2
          fi
        fi
        base="${f#Sources/}"
        base="${base#Tests/}"
        m="${base%%/*}"
        case "$m" in
          rv|rvd) ;;
          rv-judge) add_filter "RVLayaTests" ;;
          rv-c)
            add_filter "CHookPipeTests"   # macOS, by hand
            add_filter "LinuxCHookTests"
            RUN_C_UNITS=1
            ;;
          rv-guest-relay) RUN_GUEST_RELAY_UNITS=1 ;;
          # The box helper's command line, which the Mac's package builds too,
          # and what its VM starts with on Linux.
          rv-microvm|rv-guest-init)
            if [[ "$(uname -s)" == Linux ]]; then
              add_filter "RVFirecrackerTests"
            elif [[ "$m" == rv-microvm ]]; then
              RUN_MICROVM_PACKAGE=1
            fi
            ;;
          # Shared test laws: run every test target that depends on it.
          RVTestLaws) changed_modules="${changed_modules:+$changed_modules }RVTestLaws" ;;
          # Modules split out of RVIsolation keep their tests in RVIsolationTests.
          RVIsolation?*|RVSecrets|RVEgress) add_filter "RVIsolationTests" ;;
          *Tests) add_filter "$m" ;;
          *) add_filter "${m}Tests" ;;
        esac
        case "$f" in
          Sources/*) changed_modules="${changed_modules:+$changed_modules }$m" ;;
        esac
        ;;
    esac
  done <<<"$files"

  if [[ "$package_touched" -eq 1 ]]; then
    for d in Tests/*Tests; do
      [[ -d "$d" ]] || continue
      add_filter "$(basename "$d")"
    done
  elif [[ -n "$changed_modules" ]]; then
    local dependents
    # shellcheck disable=SC2086  # word-split the module list on purpose
    if dependents="$(reverse_dependent_tests $changed_modules)"; then
      while IFS= read -r t; do
        add_filter "$t"
      done <<<"$dependents"
    else
      printf "gate: could not read the package graph; dependents' tests not added\n" >&2
    fi
  fi
}

if [[ "$EXPLICIT" -eq 0 ]]; then
  infer_filters
  if [[ "$QUIET" -eq 0 && -n "$FILTERS" ]]; then
    printf "gate: inferred filters: %s\n" "$FILTERS"
  fi
fi

# Explicit empty --filter / blank names must not green-exit after preflight alone.
# Non-SPM suites (guest relay, rv-microvm package) count as tests.
if [[ -z "$FILTERS" && "$RUN_GUEST_RELAY_UNITS" -eq 0 && "$RUN_MICROVM_PACKAGE" -eq 0 ]]; then
  if [[ "$EXPLICIT" -eq 1 ]]; then
    printf "gate: empty filter list; pass e.g. Scripts/gate.sh RVDomainTests\n" >&2
  else
    printf "gate: no test filters inferred; pass e.g. Scripts/gate.sh RVDomainTests\n" >&2
  fi
  if [[ "$JSON" -eq 1 ]]; then
    not_run swift-test "no test filters inferred from the changed files; pass e.g. Scripts/gate.sh --json RVDomainTests"
    json_finish 2
  fi
  exit 2
fi

# run_stage NAME COMMAND...: plain mode streams; --json logs and records.
run_stage() {
  local name="$1" code=0
  shift
  if [[ "$JSON" -eq 1 ]]; then
    "$@" >"$LOGS/$name.log" 2>&1 || code=$?
    python3 "$REPORT" stage "$name" "$code" "$LOGS/$name.log" | record
  else
    "$@" || code=$?
  fi
  return "$code"
}

# One invocation: each `swift test --filter` re-plans and re-typechecks the
# graph, so a dozen filters cost a dozen plannings. The alternation matches
# the same union the loop ran.
fail=0
if [[ -n "$FILTERS" ]]; then
  FILTER_REGEX="${FILTERS// /|}"
  if [[ "$QUIET" -eq 0 ]]; then
    printf "gate: Scripts/swift-6.4 test --filter %s\n" "$FILTER_REGEX"
  fi
  if [[ "$JSON" -eq 1 ]]; then
    code=0
    # A file, not a pipe: test children that outlive the runner hold a pipe open.
    "$SWIFT_WRAP" test --filter "$FILTER_REGEX" >"$LOGS/swift-test.log" 2>&1 || code=$?
    python3 "$REPORT" swift-test "$LOGS/swift-test.log" "$code" "$FILTER_REGEX" | record
    tail -n 1 "$RECORDS" | grep -q '"status":"PASS"' || fail=1
  else
    # A log file and `tail -f`, not a pipe, for the same reason. The report
    # reads the log because `swift test` exits 0 when no test matched.
    code=0
    log="$(mktemp "${TMPDIR:-/tmp}/rv-gate-swift-test.XXXXXX")"
    tail -n +1 -f "$log" &
    follow=$!
    trap 'kill "$follow" 2>/dev/null || true; rm -f "$log"' EXIT
    "$SWIFT_WRAP" test --filter "$FILTER_REGEX" >"$log" 2>&1 || code=$?
    sleep 1  # let tail print the last lines
    kill "$follow" 2>/dev/null || true
    result="$(python3 "$REPORT" swift-test "$log" "$code" "$FILTER_REGEX")"
    if [[ "$result" != *'"status":"PASS"'* ]]; then
      printf 'gate: swift test --filter %s: %s\n' "$FILTER_REGEX" \
        "$(printf '%s' "$result" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("why", "failed"))')" >&2
      fail=1
    fi
  fi
fi

if [[ "$RUN_GUEST_RELAY_UNITS" -eq 1 ]]; then
  [[ "$QUIET" -eq 1 ]] || printf "gate: Sources/rv-guest-relay/tests/run.sh\n"
  if ! run_stage guest-relay-units "$ROOT/Sources/rv-guest-relay/tests/run.sh"; then
    fail=1
  fi
fi

if [[ "$RUN_MICROVM_PACKAGE" -eq 1 ]]; then
  [[ "$QUIET" -eq 1 ]] || printf "gate: Scripts/swift-6.4 test --package-path Packages/rv-microvm\n"
  if ! run_stage rv-microvm-tests "$SWIFT_WRAP" test --package-path "$ROOT/Packages/rv-microvm"; then
    fail=1
  fi
fi

if [[ "$RUN_C_UNITS" -eq 1 ]]; then
  if [[ "$QUIET" -eq 0 ]]; then
    printf "gate: Sources/rv-c/tests/run.sh\n"
  fi
  if ! run_stage c-hook-units "$ROOT/Sources/rv-c/tests/run.sh"; then
    fail=1
  fi
fi

if [[ "$JSON" -eq 1 ]]; then
  json_finish "$fail"
fi
exit "$fail"
