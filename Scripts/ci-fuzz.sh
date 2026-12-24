#!/usr/bin/env bash
# Scripts/ci-fuzz.sh BIN_DIR SECONDS HARNESS...
#
# Seeds and runs libFuzzer harnesses (docs/fuzzing.md) side by side, at most
# one per core. Every harness runs to its end whatever the others do; the
# script then prints each log and fails, naming every harness that failed.
# Corpus, log and crash inputs are kept under fuzz-run/<harness>/.
set -euo pipefail

if [[ $# -lt 3 ]]; then
  printf 'usage: %s BIN_DIR SECONDS HARNESS...\n' "$(basename "$0")" >&2
  exit 2
fi
bin_dir="$1"
seconds="$2"
shift 2

# harness -> "source directory|max_len|dictionary"
#
# max_len reaches past each parser's cap: the 64 KiB gateway head, the 16 KiB
# TLS record (+ split byte), and commandByteCap (65,536); shell-parse takes
# the same command inputs as normalize. mcp-json spans two of readLines'
# 64 KiB reads; secret-rewrite holds its whole input layout (1 + 256 + 256 +
# 1,024 bytes). procfs holds a socket table of a few dozen rows.
settings() {
  case "$1" in
    gateway-request) echo "GatewayRequest|66000|Fuzz/GatewayRequest/http.dict" ;;
    tls-client-hello) echo "TLSClientHello|17100|" ;;
    normalize) echo "Normalize|70000|Fuzz/Normalize/shell.dict" ;;
    shell-parse) echo "ShellParse|70000|Fuzz/Normalize/shell.dict" ;;
    mcp-json) echo "MCPJSON|140000|Fuzz/MCPJSON/json.dict" ;;
    secret-rewrite) echo "SecretRewrite|1600|Fuzz/SecretRewrite/rewrite.dict" ;;
    procfs) echo "ProcFS|4096|Fuzz/ProcFS/procfs.dict" ;;
    *) printf 'ci-fuzz: unknown harness %s\n' "$1" >&2; return 1 ;;
  esac
}

seed() { # directory under Fuzz/, corpus directory
  if [[ -d "Fuzz/$1/seeds" ]]; then cp Fuzz/"$1"/seeds/* "$2"/; fi
  if [[ "$1" == Normalize || "$1" == ShellParse ]]; then
    # One file per `command` string in the gate corpora.
    python3 -I - Tests/RVEngineTests/Fixtures/corpus "$2" <<'PY'
import json, pathlib, sys
source, out = map(pathlib.Path, sys.argv[1:])
for name in ["deny", "near-miss", "door-bypass", "agent-parse-stress"]:
    cases = json.loads((source / f"{name}.json").read_text())["cases"]
    for i, case in enumerate(c for c in cases if c.get("command")):
        (out / f"{name}-{i}").write_text(case["command"])
PY
  fi
}

# A wrong name or a harness that was not built fails before anything runs.
for harness in "$@"; do
  settings "$harness" >/dev/null
  [[ -x "$bin_dir/rv-fuzz-$harness" ]] || { printf 'ci-fuzz: %s/rv-fuzz-%s is not built\n' "$bin_dir" "$harness" >&2; exit 1; }
done

cores="$(getconf _NPROCESSORS_ONLN)"
declare -A pids
for harness in "$@"; do
  IFS='|' read -r dir max_len dict < <(settings "$harness")
  run="fuzz-run/$harness"
  mkdir -p "$run/corpus" "$run/artifacts"
  seed "$dir" "$run/corpus"
  while (($(jobs -pr | wc -l) >= cores)); do sleep 1; done
  echo "ci-fuzz: $harness, $(find "$run/corpus" -type f | wc -l) seed inputs"
  "$bin_dir/rv-fuzz-$harness" "$run/corpus" \
    -max_total_time="$seconds" -timeout=10 -rss_limit_mb=4096 -max_len="$max_len" \
    ${dict:+-dict="$dict"} -artifact_prefix="$run/artifacts/" >"$run/log" 2>&1 &
  pids[$harness]=$!
done

failed=()
for harness in "$@"; do
  status=0
  wait "${pids[$harness]}" || status=$?
  echo "::group::$harness (exit $status)"
  cat "fuzz-run/$harness/log"
  echo "::endgroup::"
  if [[ "$status" -ne 0 ]]; then
    failed+=("$harness")
    tail -n 40 "fuzz-run/$harness/log"
    echo "::error::fuzz harness $harness failed with exit code $status"
  else
    grep -E '^Done [0-9]+ runs' "fuzz-run/$harness/log" || true
  fi
done
[[ ${#failed[@]} -eq 0 ]]
