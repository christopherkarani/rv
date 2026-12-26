#!/usr/bin/env bash
# rv preflight — structural checks for the package (value types, evaluate purity, corpus).
#
# Usage:
#   Scripts/preflight.sh              # run all checks, exit 1 on any failure
#   Scripts/preflight.sh --quiet      # only print failures
#   Scripts/preflight.sh --check NAME # run one check (see --list)
#   Scripts/preflight.sh --list       # list available checks
#   Scripts/preflight.sh --json       # one JSON line per check (Scripts/gate-report.py)
#
# Does NOT run swift test. Pair with: swift test --filter <Target>Tests
# Does NOT require 6.4 on PATH — that's the caller's job (Scripts/swift-6.4).
# Requires: bash, grep, find, sed, python3 (for corpus + Package.swift structural checks).

set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SOURCES="$ROOT/Sources"
TESTS="$ROOT/Tests"
CORPUS="$TESTS/RVEngineTests/Fixtures/corpus"

# Declare hidden dependencies up front so the checks fail loudly, not silently.
# corpus-quarantine, corpus-landmines, and test-target-isolation delegate to
# python3; if it is missing the empty result must NOT read as "no violations".
command -v python3 >/dev/null 2>&1 || {
  printf "preflight: python3 required (corpus + Package.swift checks)\n" >&2
  exit 127
}
for _d in "$SOURCES" "$TESTS"; do
  [ -d "$_d" ] || { printf "preflight: missing expected directory %s\n" "$_d" >&2; exit 1; }
done

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

QUIET=0
FAILURES=0
WARNINGS=0

print_list() {
  cat <<'EOF'
Available checks:
  value-types           No class/actor outside service/TUI/policy/analytics/isolation/operatorUI
  no-isdenied           No boolean isDenied anywhere in Sources
  no-force-unwrap       No try! or force-unwrap (!) on production paths
  no-force-cast         No as! on production paths
  no-fatal              No fatalError on production paths
  no-precondition-failure No preconditionFailure on production paths
  no-iuo                No implicitly unwrapped optionals on production paths
  no-exported-import    No @_exported import anywhere
  diagnose-reason       Every @diagnose warning exception names a reason:
  evaluate-pure         RVEngine evaluate has no Date(), FileManager, or ProcessInfo
  no-bypass             No RV_BYPASS or env that skips evaluate
  no-ns-home             No NSHomeDirectory() in Sources or Tests
  no-os-log-cmdtext     No command text written to os_log (structural check)
  name-hygiene          No leftover dcg/ryk tokens in product files (letter-bounded; rykanv brand/domain allowed)
  one-cli-surface       README/help must not list rv-cli as a command
  no-xctest             Tests use Swift Testing, not XCTest
  no-main-in-library     No main.swift or @main in library targets
  graph-no-engine-packs  RVEngine does not import RVPacks
  corpus-quarantine     reset-hard and fork-bomb are not in quarantine.json
  corpus-landmines      near-miss.json retains required landmine commands
  corpus-structure      All corpus files have valid schema (cases array)
  test-target-isolation Only RVCorpusTests may list 3+ module deps (known ones: Scripts/agent-rules/test-target-modules.txt)
  isolation-test-modules RVIsolationTests may depend on RVIsolation*, RVSecrets, RVEgress, rv-isolation-exec, and rv-pty-claim only
  file-lines            No Sources Swift file over 800 lines (ratchet: Scripts/agent-rules/)
  unsafe-concurrency    @unchecked Sendable/nonisolated(unsafe)/@preconcurrency carry an invariant comment (ratchet)
  module-layers         Every Sources module imports only modules on a lower layer (Scripts/agent-rules.py MODULE_LAYERS)
  core-imports          RVDomain/RVEngine/RVHooks import only their allowed modules
  no-run-output         No committed .log, or .txt/.json/.jsonl under docs/ (run output goes on the PR)
  core-purity           No Date()/FileManager/ProcessInfo in RVDomain/RVPacks (ratchet)
  clock-injected        No Date()/Date.now in RVDomain or RVPolicy, default arguments included
  hook-wire             One indeterminate sentence; no allow inferred from nil hostDenyText
  corpus-landmines-full All 17 near-miss landmines stay allow; corpus row floors
  agent-text-refs       Agent-facing text (CLAUDE.md, CONTEXT.md, any skills) names only real paths
  unwired-api           No Sources API whose only callers are tests (allowlist: Scripts/unwired-api.allow)
  allow-sites           Every file that writes an allow verdict is on record with a reason (fail closed)
  unsafe-total          Count of @unchecked Sendable/nonisolated(unsafe)/@preconcurrency only goes down
  test-force-unwrap     No x! inside #expect/#require in Tests (ratchet)
  disabled-tests        .disabled/withKnownIssue per test file can't grow (ratchet)
  lock-body-length      withLock closures stay short; logic lives in the guarded value (ratchet)
  rule-name-sniff       No substring tests on rule/pack names outside RuleEffect.swift (ratchet)
  floor-shape           EvaluationResult -> EvaluationResult functions return VerdictFloor.hold (ratchet)
  silent-skips          No bare return or printed skip marker on an environment check in Tests
  concurrency-style     NSLock/NSCondition, queue.sync and @unchecked *Box classes only go down
  unsafe-kept           Every kept concurrency hatch in unsafe-kept.txt still exists, with a reason
  untyped-json          [String: Any] / JSONSerialization per file only go down (ratchet)
  one-json-type         JSON value enums live in RVDomain only (ratchet)
  typed-throws          Decision-core files declare what they throw (ratchet; docs/swift.md)
  swallowed-errors      try? per decision-core file can't grow (ratchet; docs/swift.md)
  engine-regex          rv's regexes go through EngineRegex; none reads a compile error as no match
  verdict-default       No default: arm in a switch over allow/deny/ask/indeterminate (ratchet)
  modern-idioms         filter{}.count and #expect(throws: any Error) only go down (docs/swift.md)
  memory-safety         Strict-memory-safety modules stay strict, unsafe has a reason, unsafe-API caps only go down
  comparable-law        Every hand-written < has a strictTotalOrderViolations test
  no-rank-int           Verdict/mode order is one Comparable, not Int rank tables
  error-description     An Error with a computed message/reason/text property is CustomStringConvertible
  owner-check-spi       Only the files that ask the owner can make an OwnerApproval
  command-shapes        A ReadCommand or GateCommand never prints, asks, reaches rvd or writes on its own
  one-test-rng          Tests draw randomness from RVTestLaws.SplitMix64, no private copies
  stringly-id           Stored String ids/sessions/digests in RVDomain/RVPolicy/RVEngine only go down
  flag-soup             Functions with 4+ Bool state locals only go down (ratchet)
  long-signatures       RVIsolation functions with 10+ parameters only go down (ratchet)
  raw-descriptors       RVIsolation descriptors closed by hand only go down (OwnedDescriptor)
  ignored-params        No RVIsolation function throws a parameter away with _ = name
  bool-params           isolation functions and inits with 3+ Bool parameters only go down (ratchet)
  result-returns        RVIsolation functions returning Result only go down; throw a typed error (ratchet)
  linux-header          CRVLinux's header names no type of the system's (it breaks release builds)
  cli-style             rv: prefixes, → marks, raw escapes and palette slots on rv's screens only go down (docs/cli-style.md)
  rules-wired           Every check in Scripts/agent-rules.py is run here
EOF
}

# ─── Helpers ─────────────────────────────────────────────────────────────────

# Indent stdin by four spaces. Used for diagnostic detail under ✗/⚠ lines.
# (shellcheck SC2001 prefers ${var//...} but that does not prefix multi-line.)
indent() { sed 's/^/    /'; }

# Count matches; return 0 (pass) if count is 0, 1 (fail) otherwise.
# Prints the count and any matching lines (unless --quiet).
check_empty() {
  local label="$1"
  local pattern="$2"
  shift 2
  local matches
  matches=$(grep -rn -- "$pattern" "$@" 2>/dev/null || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "$label"; fi
    return 0
  else
    printf "  %b✗ %s%b (%d match%s)\n" "$RED" "$label" "$NC" "$count" "$([ "$count" -ne 1 ] && echo es || true)"
    if [ "$QUIET" -eq 0 ]; then
      echo "$matches" | head -15 | indent
      [ "$count" -gt 15 ] && echo "    … ($(( count - 15 )) more)"
    fi
    return 1
  fi
}

# ─── Checks ──────────────────────────────────────────────────────────────────

check_value_types() {
  # Reference types (class, actor) outside the allowed edges.
  #   class  — RVService/RVXPC (XPC/NSObject) and RVWorkspaceTUI/RVOperatorUI/
  #            RVGlanceUI (framework/session adapters).
  #   actor  — RVService, RVPolicy, RVAnalytics, and RVIsolation (LocalExecutor).
  #   RVIsolation*, RVSecrets, RVEgress — RVIsolation and the modules split out of it
  #            keep its allowance: they own processes, sockets and kernel state.
  #            Domain/Engine/Packs/Presentation remain value-only.
  #   RVMCP/MCPGatewayRuntime.swift — owns upstream processes and reader
  #            threads; RVMCP/MCPRemoteUpstream.swift — URLSession delegates
  #            (NSObject subclasses); the rest of RVMCP stays value-only.
  #   RVMCP/MCPSandbox+PinnedScratch.swift HeldDirectory — owns one directory fd and
  #            closes it on deinit; arrays of held ancestors rely on that.
  #   RVMCPCustodianCore — the custodian service edge (XPC listener,
  #            idle watchdog), mirroring RVService; and
  #            RVMCP/CustodianXPCClient.swift — its libxpc client handle,
  #            mirroring XPCEvaluateClient. The key logic stays value-only.
  #   RVMCP/MCPShutdownSignals.swift Heard and rv-mcp-signal-probe Count —
  #            each holds a Mutex shared by escaping signal-source handlers
  #            and the code that reads it; a struct holding a Mutex is
  #            noncopyable and cannot be captured by an escaping closure and
  #            still read elsewhere, so the shared state is a reference.
  #            MCPShutdownSignals itself holds the signal sources and the
  #            dispositions it replaced, has one owner (serve, or the
  #            probe) and is cancelled once by it. MCPPlanning (same file)
  #            is one plan's result and wake-up, shared by the planning
  #            thread that fills it and serve's thread that waits on it.
  #   RVMCP/MCPOutbox.swift MCPOutbox, MCPLogRelay, MCPBacklog,
  #            MCPWriteProgress — each is one queue or count shared by the
  #            thread that drains or charges it and every thread that adds
  #            to it or reads it, waited on through a lock and condition:
  #            a copy would be a second queue that nobody drains.
  #   RVMCP/MCPProcessGroup.swift MCPProcessGroup and MCPExitGate, and
  #            RVMCP/MCPLaunchEnd.swift MCPLaunchEnd — one live process
  #            group (its pid, signalled only while its leader is unreaped)
  #            and the reap it reports, shared by its supervisor thread, the
  #            reader thread and the gateway queue; `MCPSupervisedGroup` is
  #            an AnyObject protocol, as SecretPlaceholderGroup is.
  #   rv-mcp-probe GatewaySink — the secrets gateway's `SecretResponseSink`
  #            is an `AnyObject` protocol, so the probe's sink is a class.
  #   RVBoxHost — the box VM's holder: every class is one live thing (a
  #            connection, a relay's listeners, a guest process), as in
  #            RVIsolation.
  #   RVFirecracker — one command in a Firecracker VM: its connection, the
  #            thread that reads it and the queue that writes it.
  #   RVDomain/SharedState.swift Locked and OneShot — the two shared-state
  #            primitives (a Mutex, and a Mutex plus a semaphore) that
  #            escaping callbacks and worker threads share by reference;
  #            a copy would be a second lock guarding nothing. Every other
  #            RVDomain type stays a value.
  #   RVJudgePool — the judge pool's process edge (supervisor queue and
  #            timer, worker processes and their pipes, the libxpc listener
  #            and client), mirroring RVService. Its routing logic, PoolCore,
  #            stays a value type.
  # A leading attribute (@MainActor, @objc, @unchecked Sendable, …) or access
  # modifier (public/package/internal/…/final) must not hide a declaration, so
  # we match the keyword on a line that may start with any run of those tokens.
  local pat='^\s*(@[A-Za-z][A-Za-z0-9_ ]*\s)?(public |package |internal |private |fileprivate |open |final )*(class|actor) '
  local matches
  matches=$(grep -rnE "$pat" "$SOURCES" --include='*.swift' \
    | grep -vE 'Sources/(RVBoxHost|RVFirecracker)/' \
    | grep -v 'Sources/RVService/' | grep -v 'Sources/RVXPC/' | grep -v 'Sources/RVPolicy/' | grep -v 'Sources/RVAnalytics/' \
    | grep -vE 'Sources/(RVIsolation[A-Za-z]*|RVSecrets|RVEgress)/' | grep -v 'Sources/RVWorkspaceTUI/' | grep -v 'Sources/RVLaya/' \
    | grep -v 'Sources/RVOperatorUI/' | grep -v 'Sources/RVGlanceUI/' | grep -v 'Sources/RVMCPCustodianCore/' | grep -v 'Sources/RVJudgePool/' \
    | grep -v 'Sources/RVMCP/MCPGatewayRuntime.swift:' \
    | grep -v 'Sources/RVMCP/MCPRemoteUpstream.swift:' \
    | grep -v 'Sources/RVMCP/CustodianXPCClient.swift:' \
    | grep -vE 'Sources/RVMCP/MCPShutdownSignals.swift:[0-9]+:\s*(package |private )?final class (MCPShutdownSignals|Heard)[: ]' \
    | grep -v 'Sources/RVMCP/MCPShutdownSignals.swift:.*private final class MCPPlanning<T>: @unchecked Sendable' \
    | grep -v 'Sources/RVMCP/MCPOutbox.swift:[0-9]*:final class MCPOutbox: @unchecked Sendable' \
    | grep -v 'Sources/RVMCP/MCPOutbox.swift:[0-9]*:final class MCPLogRelay: Sendable' \
    | grep -v 'Sources/RVMCP/MCPOutbox.swift:[0-9]*:final class MCPBacklog: @unchecked Sendable' \
    | grep -v 'Sources/RVMCP/MCPOutbox.swift:[0-9]*:final class MCPWriteProgress: Sendable' \
    | grep -v 'Sources/RVMCP/MCPProcessGroup.swift:[0-9]*:final class MCPProcessGroup: MCPSupervisedGroup' \
    | grep -v 'Sources/RVMCP/MCPProcessGroup.swift:[0-9]*:final class MCPExitGate: Sendable' \
    | grep -v 'Sources/RVMCP/MCPLaunchEnd.swift:[0-9]*:final class MCPLaunchEnd: Sendable' \
    | grep -v 'Sources/RVMCP/MCPApprovals.swift:[0-9]*:public final class MCPShownCodes: Sendable' \
    | grep -vE 'Sources/RVDomain/SharedState.swift:[0-9]+:public final class (Locked|OneShot)<Value: Sendable>: Sendable \{' \
    | grep -v 'Sources/rv-mcp-signal-probe/main.swift:.*final class Count' \
    | grep -v 'Sources/rv-mcp-probe/main.swift:.*final class GatewaySink: SecretResponseSink' \
    | grep -v 'Sources/RVMCP/CustodianSocketClient.swift:' \
    | grep -v 'Sources/RVMCP/MCPSandbox+PinnedScratch.swift:.*final class HeldDirectory' || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "No class/actor outside service/TUI/policy/analytics/isolation/operatorUI"; fi
    return 0
  else
    printf "  %b✗ class/actor outside RVService/RVWorkspaceTUI/RVPolicy/RVAnalytics/RVIsolation%b (%d)\n" "$RED" "$NC" "$count"
    echo "$matches" | head -15 | indent
    return 1
  fi
}

check_no_isdenied() {
  check_empty "No boolean isDenied" 'isDenied' "$SOURCES" --include='*.swift'
}

check_no_force_unwrap() {
  # try! and force-unwrap (!) on production paths.
  # The `!` form excludes != and !== so we catch optional! but not inequality.
  # Uses grep -E (ERE) because the pattern needs alternation + char class.
  local fail=0
  check_empty "No try! in Sources" 'try!' "$SOURCES" --include='*.swift' || fail=1
  local matches
  matches=$(grep -rnE '[]A-Za-z0-9_)}]!([^=]|$)' "$SOURCES" --include='*.swift' 2>/dev/null || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "No force-unwrap (!) in Sources"; fi
  else
    printf "  %b✗ force-unwrap (!) in Sources%b (%d)\n" "$RED" "$NC" "$count"
    echo "$matches" | head -15 | indent
    fail=1
  fi
  return $fail
}

check_diagnose_reason() {
  # Every target treats warnings as errors (Package.swift). An exception is
  # a @diagnose attribute on one declaration, and it must say why: a
  # non-empty reason: "..." inside the attribute, which may span lines.
  local matches count
  matches=$(python3 -I - "$SOURCES" "$TESTS" "$ROOT/Fuzz" <<'PY'
import os, re, sys
attr = re.compile(r'@diagnose\s*\(((?:[^()"]|"(?:[^"\\]|\\.)*")*)\)')
reason = re.compile(r'\breason\s*:\s*"(?:[^"\\]|\\.)+"')
for root in sys.argv[1:]:
    for folder, _, names in os.walk(root):
        for name in names:
            if not name.endswith(".swift"):
                continue
            path = os.path.join(folder, name)
            text = open(path, encoding="utf-8", errors="replace").read()
            # Blank out // comments, keeping offsets for line numbers.
            code = re.sub(r'//[^\n]*', lambda m: " " * len(m.group(0)), text)
            for match in attr.finditer(code):
                if not reason.search(match.group(1)):
                    line = code.count("\n", 0, match.start()) + 1
                    print(f"{path}:{line}: {' '.join(match.group(0).split())}")
PY
)
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "@diagnose names a reason"; fi
    return 0
  fi
  printf "  %b✗ %s%b (%d)\n" "$RED" "@diagnose without reason: \"...\"" "$NC" "$count"
  echo "$matches" | head -15 | indent
  return 1
}

check_no_exported_import() {
  # Former RVEngine/RVPacks @_exported T1 debt was removed (explicit imports
  # at use sites). Any @_exported anywhere now fails.
  check_empty "No @_exported import" '@_exported' "$SOURCES" --include='*.swift'
}

check_no_force_cast() {
  check_empty "No as! in Sources" 'as!' "$SOURCES" --include='*.swift'
}

check_no_fatal() {
  check_empty "No fatalError in Sources" 'fatalError' "$SOURCES" --include='*.swift'
}

check_no_precondition_failure() {
  # No preconditionFailure traps: failures are typed errors, cancellations
  # map to .cancelled, and unreachable-but-unprovable paths return
  # nil/Result. Call-site precondition() validation is out of scope (two
  # by-construction sites remain); extending this check to ban it is future
  # work, not a rename away from it.
  check_empty "No preconditionFailure in Sources" 'preconditionFailure' "$SOURCES" --include='*.swift'
}

check_no_iuo() {
  # Implicitly unwrapped optionals in var/let decls, params, computed
  # properties, return positions, typealiases, and enum case payloads
  # (case foo(String!), labeled or multi-case). `!` followed by an
  # identifier char, `(` or `=` is prefix negation, a call, or a comparison,
  # not an IUO; full-line comments are filtered. Validated both ways
  # (catches planted decl/return/typealias/case-payload IUOs, zero hits on
  # the clean tree).
  local id='[A-Za-z_][A-Za-z0-9_]*'
  local first='[^ =/{!";]'
  local span='[^=/{";]*'
  local bang='!([^A-Za-z0-9_(=]|$)'
  local decl="((var|let)[ \t]+${id}[ \t]*|[,(][ \t]*${id}[ \t]*):[ \t]*${first}${span}${bang}"
  local ret="->[ \t]*${first}${span}${bang}"
  local alias="typealias[ \t]+${id}[ \t]*=[ \t]*${first}${span}${bang}"
  local payload="case[ \t][^;{=]*\\([ \t]*${first}${span}${bang}"
  local matches
  matches=$(grep -rn --include='*.swift' -E "${decl}|${ret}|${alias}|${payload}" "$SOURCES" 2>/dev/null | grep -vE ':[0-9]+:[ \t]*//' || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "No implicitly unwrapped optionals in Sources"; fi
    return 0
  else
    printf "  %b✗ implicitly unwrapped optional in Sources%b (%d)\n" "$RED" "$NC" "$count"
    echo "$matches" | head -15 | indent
    return 1
  fi
}

check_evaluate_pure() {
  # Functional core: only RVEngine's evaluate must be pure. RVCLI/RVService are
  # the imperative shell and may touch Date/FileManager/ProcessInfo.
  local fail=0
  local engine="$SOURCES/RVEngine"
  check_empty "evaluate pure: no Date()" 'Date()' "$engine" --include='*.swift' || fail=1
  check_empty "evaluate pure: no FileManager" 'FileManager' "$engine" --include='*.swift' || fail=1
  check_empty "evaluate pure: no ProcessInfo" 'ProcessInfo' "$engine" --include='*.swift' || fail=1
  return $fail
}

check_no_bypass() {
  check_empty "No RV_BYPASS or skip-evaluate env" 'RV_BYPASS' "$SOURCES" --include='*.swift'
}

check_no_ns_home() {
  local fail=0
  check_empty "No NSHomeDirectory() in Sources" 'NSHomeDirectory' "$SOURCES" --include='*.swift' || fail=1
  check_empty "No NSHomeDirectory() in Tests" 'NSHomeDirectory' "$TESTS" --include='*.swift' || fail=1
  return $fail
}

check_no_os_log_cmdtext() {
  # Structural: if os_log/OSLog/Logger is used, flag for manual review.
  # PLAN says "no command text in os_log". We can't detect command text in logs
  # structurally, but we can flag os_log usage for review.
  local matches
  matches=$(grep -rn 'os_log\|OSLog\|Logger(' "$SOURCES" --include='*.swift' || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -eq 0 ]; then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "No os_log usage (no command-text risk)"; fi
    return 0
  else
    printf "  %b⚠ os_log/Logger usage%b (%d site%s — verify no command text)\n" "$YELLOW" "$NC" "$count" "$([ "$count" -ne 1 ] && echo s || true)"
    if [ "$QUIET" -eq 0 ]; then
      echo "$matches" | head -10 | indent
    fi
    WARNINGS=$((WARNINGS + 1))
    return 0
  fi
}

check_name_hygiene() {
  # No dcg or ryk tokens in product files.
  # Product exception: rykanv / Rykan V / rykanv.com are brand/domain,
  # not leftover ryk. A line whose only hit is inside those forms is allowed.
  # Bare ryk (CLI/product name), .ryk policy paths, and dcg still FAIL.
  #
  # Matches are letter-bounded so an identifier that only contains the letter
  # sequence (Foundation URLResourceKey.isDirectoryKey) is not a leftover.
  #
  # Two tiers:
  #   FAIL  — leftover token in product code (any tracked file under ROOT
  #           except the excluded paths below). Scanning the whole tree (not
  #           a hardcoded file allowlist) means a NEW root file (CHANGELOG.md,
  #           install script, …) is covered automatically.
  #   WARN  — token in agent-config dotfiles (.ryk, .claude-plugin, .agents)
  #           These are pre-existing multi-tool configs, not product code, but
  #           worth surfacing so an agent doesn't "clean up" what looks stray.
  #
  # Excludes: .build, .git, .worktrees (worktree copies are not product files),
  # Scripts/preflight.sh (self — must contain the tokens), .gitignore.
  #
  # Uses POSIX grep (not rg) so there is no hidden ripgrep dependency.
  # python3 (already required above) strips the allowed brand/domain forms
  # so rykanv does not count as the ryk substring.

  # Product files: whole tree, narrowed by extension, minus known-OK paths.
  local product_raw
  product_raw=$(grep -rniE '(^|[^[:alpha:]])(dcg|ryk)([^[:alpha:]]|$)' \
    "$ROOT" \
    --include='*.swift' --include='*.md' --include='*.json' --include='*.sh' --include='Package.swift' \
    2>/dev/null \
    | grep -v '/.build/' | grep -v '/.git/' | grep -v '/.worktrees/' \
    | grep -v 'Scripts/preflight.sh' \
    | grep -v '/.ryk/' | grep -v '/.claude-plugin/' | grep -v '/.agents/' \
    | grep -v '/.skynex/' \
    | grep -v '\.gitignore' || true)
  local product_matches err
  product_matches=$(printf '%s\n' "$product_raw" | python3 -c '
import re, sys
brand = re.compile(r"(?i)(?<![a-z])(?:rykanv(?:\.com)?|rykan[ \t]+v)(?![a-z])")
leftover = re.compile(r"(?i)(?<![a-z])(?:dcg|ryk)(?![a-z])")
files = set()
for raw in sys.stdin:
    line = raw.rstrip("\n")
    if not line:
        continue
    path, sep, rest = line.partition(":")
    if not sep:
        continue
    _, sep2, text = rest.partition(":")
    body = text if sep2 else rest
    if leftover.search(brand.sub("", body)):
        files.add(path)
for path in sorted(files):
    print(path)
' 2>&1) || err=1
  if [ "${err:-0}" = 1 ]; then
    printf "  %b✗ Name hygiene: brand-allow filter failed%b\n" "$RED" "$NC"
    echo "$product_matches" | indent
    return 1
  fi
  local pcount
  pcount=$(echo "$product_matches" | grep -c . || true)

  # Agent config dotfiles: warn only.
  local config_matches
  config_matches=$(grep -rli 'dcg\|ryk' \
    "$ROOT/.claude-plugin" "$ROOT/.agents" "$ROOT/.ryk" \
    2>/dev/null \
    | grep -v '/.build/' || true)
  local ccount
  ccount=$(echo "$config_matches" | grep -c . || true)

  if [ "$pcount" -gt 0 ]; then
    printf "  %b✗ Name hygiene: dcg/ryk in product files%b (%d)\n" "$RED" "$NC" "$pcount"
    echo "$product_matches" | head -15 | indent
    return 1
  fi
  if [ "$ccount" -gt 0 ]; then
    printf "  %b⚠ dcg/ryk in agent-config dotfiles%b (%d, pre-existing — not product code)\n" "$YELLOW" "$NC" "$ccount"
    WARNINGS=$((WARNINGS + 1))
  fi
  if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "Name hygiene: no dcg/ryk in product files"; fi
  return 0
}

check_one_cli_surface() {
  # Only user command is rv. On-disk operator name may live in
  # install/C/doctor internals. README and help catalogs must not tell a
  # human to type rv-cli.
  local matches
  matches=$(grep -n 'rv-cli' \
    "$ROOT/README.md" \
    "$SOURCES/RVCLI/Help/HelpCatalog.swift" \
    2>/dev/null || true)
  local count
  count=$(printf '%s\n' "$matches" | grep -c . || true)
  if [ "$count" -gt 0 ]; then
    printf "  %b✗ One CLI surface: rv-cli in README or help%b (%d)\n" "$RED" "$NC" "$count"
    echo "$matches" | head -10 | indent
    return 1
  fi
  if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "One CLI surface: README/help do not list rv-cli"; fi
  return 0
}

check_no_xctest() {
  # Word-boundary: avoid matching import XCTestHelper / import XCTestMocks.
  check_empty "Tests use Swift Testing, not XCTest" 'import XCTest$' "$TESTS" --include='*.swift'
}

check_no_main_in_library() {
  # main.swift or @main only in executable targets.
  local fail=0
  local matches
  matches=$(find "$SOURCES" -name 'main.swift' \
    | grep -v 'Sources/rv/' | grep -v 'Sources/rvd/' \
    | grep -v 'Sources/rv-workspace-host/' | grep -v 'Sources/rv-terminal-probe/' | grep -v 'Sources/rv-run-probe/' | grep -v 'Sources/rv-mcp-probe/' | grep -v 'Sources/rv-mcp-signal-probe/' \
    | grep -v 'Sources/rv-operator-ui/' | grep -v 'Sources/rv-menu/' | grep -v 'Sources/rv-judge/' | grep -v 'Sources/rv-hook-local/' \
    | grep -v 'Sources/rv-microvm/' | grep -v 'Sources/rv-mcp-custodian/' | grep -v 'Sources/rv-mcp-custodian-linux/' || true)
  local count
  count=$(echo "$matches" | grep -c . || true)
  if [ "$count" -gt 0 ]; then
    printf "  %b✗ main.swift in library target%b (%d)\n" "$RED" "$NC" "$count"
    echo "$matches" | head -10 | indent
    fail=1
  else
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "No main.swift in library targets"; fi
  fi
  # @main in library target source files
  local amatches
  amatches=$(grep -rn '@main' "$SOURCES" --include='*.swift' \
    | grep -v 'Sources/rv/' | grep -v 'Sources/rvd/' \
    | grep -v 'Sources/rv-workspace-host/' | grep -v 'Sources/rv-terminal-probe/' | grep -v 'Sources/rv-run-probe/' | grep -v 'Sources/rv-mcp-probe/' | grep -v 'Sources/rv-mcp-signal-probe/' \
    | grep -v 'Sources/rv-operator-ui/' | grep -v 'Sources/rv-menu/' | grep -v 'Sources/rv-judge/' | grep -v 'Sources/rv-hook-local/' \
    | grep -v 'Sources/rv-microvm/' | grep -v 'Sources/rv-mcp-custodian/' | grep -v 'Sources/rv-mcp-custodian-linux/' || true)
  local acount
  acount=$(echo "$amatches" | grep -c . || true)
  if [ "$acount" -gt 0 ]; then
    printf "  %b✗ @main in library target%b (%d)\n" "$RED" "$NC" "$acount"
    echo "$amatches" | head -10 | indent
    fail=1
  fi
  return $fail
}

check_graph_no_engine_packs() {
  check_empty "RVEngine does not import RVPacks" 'import RVPacks' "$SOURCES/RVEngine" --include='*.swift'
}

check_corpus_quarantine() {
  # Never quarantine reset-hard or fork-bomb: not the rule (`rule_id` is
  # pack:pattern), not the command itself. Notes are not read, so one that
  # only mentions them passes.
  local fail=0
  local qfile="$CORPUS/quarantine.json"
  if [ ! -f "$qfile" ]; then
    printf "  %b✗ quarantine.json missing%b\n" "$RED" "$NC"
    return 1
  fi
  local found err
  found=$(python3 -c "
import json, re
d = json.load(open('$qfile'))
for c in d.get('cases', []):
    pattern = str(c.get('rule_id', '')).lower().rpartition(':')[2]
    cmd = ' '.join(str(c.get('command', '')).lower().split())
    if (re.match(r'(reset-hard|fork-bomb)(?![a-z])', pattern)
            or re.search(r'\bgit\b.*\breset\b.*--hard\b|:\s*\(\)\s*\{', cmd)):
        print(c.get('id', '?'))
" 2>&1) || err=1
  if [ "${err:-0}" = 1 ]; then
    printf "  %b✗ quarantine.json: python parse failed%b\n" "$RED" "$NC"
    echo "$found" | indent
    return 1
  fi
  local count
  count=$(echo "$found" | grep -c . || true)
  if [ "$count" -gt 0 ]; then
    printf "  %b✗ reset-hard/fork-bomb in quarantine.json%b (%d)\n" "$RED" "$NC" "$count"
    echo "$found" | indent
    return 1
  else
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "reset-hard/fork-bomb not in quarantine"; fi
    return 0
  fi
}

check_corpus_landmines() {
  # near-miss.json must retain required allow landmine commands.
  # These are the rows agents keep deleting to go green.
  local nfile="$CORPUS/near-miss.json"
  if [ ! -f "$nfile" ]; then
    printf "  %b✗ near-miss.json missing%b\n" "$RED" "$NC"
    return 1
  fi
  local missing err
  missing=$(python3 -c "
import json, re
d = json.load(open('$nfile'))
cmds = [c.get('command','').lower() for c in d.get('cases', [])]
# Each required landmine must appear as a distinct token in the command,
# not as a substring of another word (e.g. 'rg' must not match 'cargo').
required = [
    'force-with-lease',
    'checkout -b',
    'restore',
    'rg',
]
for r in required:
    # Word-boundary regex: the token must be preceded/followed by a non-word
    # char (space, quote, start/end). This prevents 'rg' matching 'cargo'.
    pattern = r'(^|[^a-z])' + re.escape(r) + r'([^a-z]|\$)'
    if not any(re.search(pattern, cmd) for cmd in cmds):
        print(r)
" 2>&1) || err=1
  if [ "${err:-0}" = 1 ]; then
    printf "  %b✗ near-miss.json: python parse failed%b\n" "$RED" "$NC"
    echo "$missing" | indent
    return 1
  fi
  local count
  count=$(echo "$missing" | grep -c . || true)
  if [ "$count" -gt 0 ]; then
    printf "  %b✗ near-miss.json missing required landmine commands%b (%d)\n" "$RED" "$NC" "$count"
    echo "$missing" | indent
    return 1
  else
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "near-miss.json retains required landmines"; fi
    return 0
  fi
}

check_corpus_structure() {
  # All four corpus files must have valid JSON with a cases array
  local fail=0
  for f in deny.json near-miss.json quarantine.json skill-table.json; do
    local path="$CORPUS/$f"
    if [ ! -f "$path" ]; then
      printf "  %b✗ %s missing%b\n" "$RED" "$f" "$NC"
      fail=1
      continue
    fi
    local err
    err=$(python3 -c "
import json
d = json.load(open('$path'))
if not isinstance(d, dict) or 'cases' not in d or not isinstance(d['cases'], list):
    print('missing cases array')
" 2>&1 || true)
    if [ -n "$err" ]; then
      printf "  %b✗ %s: %s%b\n" "$RED" "$f" "$err" "$NC"
      fail=1
    else
      if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s: valid (cases array)\n" "$GREEN" "$NC" "$f"; fi
    fi
  done
  return $fail
}

check_test_target_isolation() {
  # Only RVCorpusTests may list 3+ module deps; lists held in a variable
  # count, on every platform (test-target-modules). Two deps in a literal
  # list (a test fake) warn, except where that is known.
  local pkg="$ROOT/Package.swift"
  if [ ! -f "$pkg" ]; then
    printf "  %b✗ Package.swift missing%b\n" "$RED" "$NC"
    return 1
  fi
  local fail=0
  check_agent_rule test-target-modules || fail=1
  local warns err
  warns=$(python3 -c "
import re, sys
content = open('$pkg').read()
pattern = r'\.testTarget\(\s*name:\s*\"([^\"]+)\"\s*,\s*dependencies:\s*\[([^\]]*)\]'
for m in re.finditer(pattern, content):
    name, deps_raw = m.group(1), m.group(2)
    deps = [d.strip().strip('\"') for d in deps_raw.split(',') if d.strip()]
    # RVTestLaws: dependency-free shared test laws, not a module under test.
    module_deps = [d for d in deps if not d.startswith('.') and d != 'RVTestLaws']
    if len(module_deps) == 2 and name not in ('RVCorpusTests', 'RVServiceTests', 'RVCLITests'):
        print(f'WARN\t{name}\t{len(module_deps)} modules: {module_deps}')
" 2>&1) || err=1
  if [ "${err:-0}" = 1 ]; then
    printf "  %b✗ Package.swift: python parse failed%b\n" "$RED" "$NC"
    echo "$warns" | indent
    return 1
  fi
  if [ -n "$warns" ]; then
    printf "  %b⚠ Test target with 2 module deps%b (test fakes — review)\n" "$YELLOW" "$NC"
    echo "$warns" | indent
    WARNINGS=$((WARNINGS + 1))
  fi
  return $fail
}

check_isolation_test_modules() {
  # RVIsolationTests uses `dependencies: isolationTestDependencies`, which
  # must stay a list of its own: exactly these modules and C helpers.
  local output
  if output=$(python3 "$ROOT/Scripts/check-swift-test-preflight.py" 2>&1); then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "RVIsolationTests deps ok"; fi
    return 0
  else
    printf "  %b✗ RVIsolationTests extra Swift modules%b\n" "$RED" "$NC"
    echo "$output" | indent
    return 1
  fi
}

check_agent_rule() {
  # Rules that used to be skill prose; see Scripts/agent-rules.py.
  local output
  if output=$(python3 "$ROOT/Scripts/agent-rules.py" "$1" 2>&1); then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "$1"; fi
    return 0
  fi
  printf "  %b✗ %s%b\n" "$RED" "$1" "$NC"
  echo "$output" | tail -n +2 | head -40 | indent
  return 1
}

check_unwired_api() {
  # Same shape as check_agent_rule; see Scripts/unwired-api.py.
  local output
  if output=$(python3 "$ROOT/Scripts/unwired-api.py" 2>&1); then
    if [ "$QUIET" -eq 0 ]; then printf "  %b✓%b %s\n" "$GREEN" "$NC" "unwired-api"; fi
    return 0
  fi
  printf "  %b✗ %s%b\n" "$RED" "unwired-api" "$NC"
  echo "$output" | tail -n +2 | head -40 | indent
  return 1
}

# ─── Check registry ──────────────────────────────────────────────────────────

ALL_CHECKS=(
  value-types
  no-isdenied
  no-force-unwrap
  no-force-cast
  no-fatal
  no-precondition-failure
  no-iuo
  no-exported-import
  diagnose-reason
  evaluate-pure
  no-bypass
  no-ns-home
  no-os-log-cmdtext
  name-hygiene
  one-cli-surface
  no-xctest
  no-main-in-library
  graph-no-engine-packs
  corpus-quarantine
  corpus-landmines
  corpus-structure
  test-target-isolation
  isolation-test-modules
  file-lines
  unsafe-concurrency
  module-layers
  core-imports
  no-run-output
  core-purity
  clock-injected
  hook-wire
  corpus-landmines-full
  agent-text-refs
  unwired-api
  allow-sites
  unsafe-total
  test-force-unwrap
  rule-name-sniff
  floor-shape
  disabled-tests
  silent-skips
  concurrency-style
  unsafe-kept
  untyped-json
  one-json-type
  typed-throws
  swallowed-errors
  engine-regex
  verdict-default
  modern-idioms
  memory-safety
  comparable-law
  no-rank-int
  error-description
  owner-check-spi
  command-shapes
  lock-body-length
  one-test-rng
  stringly-id
  flag-soup
  long-signatures
  raw-descriptors
  ignored-params
  bool-params
  result-returns
  linux-header
  cli-style
  rules-wired
)

run_check() {
  case "$1" in
    value-types)            check_value_types ;;
    no-isdenied)            check_no_isdenied ;;
    no-force-unwrap)        check_no_force_unwrap ;;
    no-force-cast)          check_no_force_cast ;;
    no-fatal)               check_no_fatal ;;
    no-precondition-failure)  check_no_precondition_failure ;;
    no-iuo)                 check_no_iuo ;;
    no-exported-import)     check_no_exported_import ;;
    diagnose-reason)        check_diagnose_reason ;;
    evaluate-pure)          check_evaluate_pure ;;
    no-bypass)              check_no_bypass ;;
    no-ns-home)             check_no_ns_home ;;
    no-os-log-cmdtext)      check_no_os_log_cmdtext ;;
    name-hygiene)           check_name_hygiene ;;
    one-cli-surface)        check_one_cli_surface ;;
    no-xctest)              check_no_xctest ;;
    no-main-in-library)     check_no_main_in_library ;;
    graph-no-engine-packs)  check_graph_no_engine_packs ;;
    corpus-quarantine)      check_corpus_quarantine ;;
    corpus-landmines)       check_corpus_landmines ;;
    corpus-structure)       check_corpus_structure ;;
    test-target-isolation)  check_test_target_isolation ;;
    isolation-test-modules) check_isolation_test_modules ;;
    file-lines) check_agent_rule file-lines ;;
    unsafe-concurrency) check_agent_rule unsafe-concurrency ;;
    module-layers) check_agent_rule module-layers ;;
    core-imports) check_agent_rule core-imports ;;
    no-run-output) check_agent_rule no-run-output ;;
    core-purity) check_agent_rule core-purity ;;
    clock-injected) check_agent_rule clock-injected ;;
    hook-wire) check_agent_rule hook-wire ;;
    corpus-landmines-full) check_agent_rule corpus-landmines-full ;;
    agent-text-refs) check_agent_rule agent-text-refs ;;
    unwired-api) check_unwired_api ;;
    allow-sites) check_agent_rule allow-sites ;;
    unsafe-total) check_agent_rule unsafe-total ;;
    test-force-unwrap) check_agent_rule test-force-unwrap ;;
    rule-name-sniff) check_agent_rule rule-name-sniff ;;
    floor-shape) check_agent_rule floor-shape ;;
    disabled-tests) check_agent_rule disabled-tests ;;
    silent-skips) check_agent_rule silent-skips ;;
    concurrency-style) check_agent_rule concurrency-style ;;
    unsafe-kept) check_agent_rule unsafe-kept ;;
    untyped-json) check_agent_rule untyped-json ;;
    one-json-type) check_agent_rule one-json-type ;;
    lock-body-length) check_agent_rule lock-body-length ;;
    typed-throws) check_agent_rule typed-throws ;;
    swallowed-errors) check_agent_rule swallowed-errors ;;
    engine-regex) check_agent_rule engine-regex ;;
    verdict-default) check_agent_rule verdict-default ;;
    modern-idioms) check_agent_rule modern-idioms ;;
    memory-safety) check_agent_rule memory-safety ;;
    comparable-law) check_agent_rule comparable-law ;;
    no-rank-int) check_agent_rule no-rank-int ;;
    error-description) check_agent_rule error-description ;;
    owner-check-spi) check_agent_rule owner-check-spi ;;
    command-shapes) check_agent_rule command-shapes ;;
    one-test-rng) check_agent_rule one-test-rng ;;
    stringly-id) check_agent_rule stringly-id ;;
    flag-soup) check_agent_rule flag-soup ;;
    long-signatures) check_agent_rule long-signatures ;;
    raw-descriptors) check_agent_rule raw-descriptors ;;
    ignored-params) check_agent_rule ignored-params ;;
    bool-params) check_agent_rule bool-params ;;
    result-returns) check_agent_rule result-returns ;;
    linux-header) check_agent_rule linux-header ;;
    cli-style) check_agent_rule cli-style ;;
    rules-wired) check_agent_rule rules-wired ;;
    *) echo "Unknown check: $1"; return 1 ;;
  esac
}

# ─── Main ─────────────────────────────────────────────────────────────────────

if [ "${1:-}" = "--list" ]; then
  print_list
  exit 0
fi

if [ "${1:-}" = "--check" ]; then
  if [ -z "${2:-}" ]; then
    echo "Usage: Scripts/preflight.sh --check NAME"
    echo "Run --list for available checks."
    exit 1
  fi
  run_check "$2"
  exit $?
fi

if [ "${1:-}" = "--json" ]; then
  # One line per check: {"stage":"preflight","check":…,"status":PASS|WARN|FAIL,"detail":[…]}.
  for check in "${ALL_CHECKS[@]}"; do
    if out=$(run_check "$check" 2>&1); then status=PASS; else status=FAIL; FAILURES=$((FAILURES + 1)); fi
    printf '%s\n' "$out" | python3 "$ROOT/Scripts/gate-report.py" check "$check" "$status"
  done
  exit $FAILURES
fi

if [ "${1:-}" = "--quiet" ]; then
  QUIET=1
elif [ -n "${1:-}" ]; then
  echo "Unknown flag: $1" >&2
  echo "Usage: Scripts/preflight.sh [--quiet | --json | --check NAME | --list]" >&2
  exit 1
fi

printf "%brv preflight%b — %d checks\n" "$CYAN" "$NC" "${#ALL_CHECKS[@]}"
printf "%s\n" "────────────────────────────────────────────────────────"

for check in "${ALL_CHECKS[@]}"; do
  if ! run_check "$check"; then
    FAILURES=$((FAILURES + 1))
  fi
done

printf "%s\n" "────────────────────────────────────────────────────────"
if [ "$FAILURES" -gt 0 ]; then
  printf "%b%d failed%b" "$RED" "$FAILURES" "$NC"
else
  printf "%b0 failed%b" "$GREEN" "$NC"
fi
if [ "$WARNINGS" -gt 0 ]; then
  printf ", %b%d warning%s%b" "$YELLOW" "$WARNINGS" "$([ "$WARNINGS" -ne 1 ] && echo s || true)" "$NC"
fi
printf "\n"

exit $FAILURES
