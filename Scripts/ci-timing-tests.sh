#!/usr/bin/env bash
# Scripts/ci-timing-tests.sh pattern
# Scripts/ci-timing-tests.sh check
# Scripts/ci-timing-tests.sh run NAME COMMAND [ARG...]
#
# The timing-sensitive tests in Scripts/ci-timing-tests.txt run in CI but
# never fail a check (see that file for what belongs there).
#
#   pattern  print the list as one regex, for `swift test --skip` in the
#            blocking runs and `--filter` in the non-blocking one
#   check    fail if a listed name is not a suite + function in Tests/
#            (a free @Test function is listed as TestModule.function).
#            RV_TEST_LIST=Scripts/good-tests.txt checks that list instead.
#   run      run COMMAND (a `swift test --filter "$(... pattern)"`) and
#            always exit 0; a failure becomes a ::warning annotation and
#            the failing tests are printed at the end of the step
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIST="${RV_TEST_LIST:-$ROOT/Scripts/ci-timing-tests.txt}"

names() {
  grep -Ev '^[[:space:]]*(#|$)' "$LIST" | sed 's/[[:space:]]*$//'
}

case "${1:-}" in
  pattern)
    names | paste -sd '|' -
    ;;
  check)
    status=0
    while IFS= read -r name; do
      suite="${name%%.*}"
      test="${name#*.}"
      if [[ "$suite" == "$name" || -z "$test" ]]; then
        printf 'ci-timing-tests: %s is not Suite.function\n' "$name" >&2
        status=1
        continue
      fi
      if [[ -d "$ROOT/Tests/$suite" ]]; then
        # A free @Test function: its ID is Module.function.
        files="$(grep -rlE "func $test\b" "$ROOT/Tests/$suite" 2>/dev/null)"
      else
        files="$(grep -rlE "(struct|class|enum|extension) $suite\b" "$ROOT/Tests" 2>/dev/null)"
      fi
      if [[ -z "$files" ]] || ! grep -qE "func $test\b" $files; then
        printf 'ci-timing-tests: %s is listed but not found in Tests/ (renamed or removed? update %s)\n' "$name" "$LIST" >&2
        status=1
      fi
    done < <(names)
    exit "$status"
    ;;
  run)
    [[ $# -ge 3 ]] || { printf 'usage: %s run NAME COMMAND [ARG...]\n' "$(basename "$0")" >&2; exit 2; }
    name="$2"
    shift 2
    log="${RUNNER_TEMP:-/tmp}/timing-tests-${name//[^A-Za-z0-9_-]/_}.log"
    "$@" >"$log" 2>&1
    status=$?
    cat "$log"
    if [[ "$status" -ne 0 ]]; then
      "$ROOT/Scripts/ci-test-failures.sh" "$name (timing, non-blocking)" "$log"
      printf '::warning title=timing test (non-blocking)::%s: a timing-sensitive test failed (exit %s). This does not fail CI; see Scripts/ci-timing-tests.txt.\n' "$name" "$status"
    fi
    exit 0
    ;;
  *)
    printf 'usage: %s pattern | check | run NAME COMMAND [ARG...]\n' "$(basename "$0")" >&2
    exit 2
    ;;
esac
