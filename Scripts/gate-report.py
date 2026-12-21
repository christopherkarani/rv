#!/usr/bin/env python3
"""Scripts/gate-report.py: turn gate output into JSON lines an agent can parse.

Used by `Scripts/gate.sh --json` and `Scripts/preflight.sh --json`; each
subcommand prints one JSON object on one line.

  gate-report.py check NAME STATUS < OUTPUT     one preflight check
  gate-report.py swift-test LOG EXIT FILTER     a saved `swift test` log
  gate-report.py stage NAME EXIT LOG            any other step (C units, ...)
  gate-report.py proofs BASE                    ledger rows this branch touches
  gate-report.py verdict RECORDS                the final line, from the lines above
  gate-report.py --self-test

Status words: PASS, FAIL, WARN (a check that passed with a warning),
NOT-RUN (a stage gate skipped or could not reach). The verdict is PASS only
when every stage that ran passed and at least one test ran; it says which
VERIFY.md level that is (L1), and lists what was not run, so a green gate is
never read as a proof of more than it is. PARTIAL is a green `gate.sh --area`
run: it reaches no level. Stdlib only.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ANSI = re.compile(r"\x1b\[[0-9;]*m")

# Swift Testing console lines (see Scripts/require-tests-ran.sh for the shapes).
RUN_SUMMARY = re.compile(r"Test run with (\d+) tests? in (\d+) suites? (passed|failed) after ([0-9.]+) seconds(?: with (\d+) issues?)?")
TEST_FAILED = re.compile(r"^\S*\s*Test (?!run with )(.+?) failed after [0-9.]+ seconds")
# A trait skip and a Test.cancel both mean the test did not run what it names.
TEST_SKIPPED = re.compile(r"^\S*\s*(?:Test|Suite) (.+?) (?:skipped|was cancelled)")
ISSUE = re.compile(r"^\S*\s*Test (.+?) recorded an issue at ([^:\s]+\.swift):(\d+):(\d+): (.*)$")
COMPILE_ERROR = re.compile(r"^(\S+\.swift):(\d+):(\d+): error: (.*)$")
CRASH = re.compile(r"Fatal error|unexpected signal|ci-watchdog|error: Exited with unexpected signal")
NO_MATCH = re.compile(r"No matching test cases were run")


def emit(obj: dict) -> None:
    print(json.dumps(obj, ensure_ascii=False, separators=(",", ":")))


def clean(text: str) -> list[str]:
    return [ANSI.sub("", line).rstrip() for line in text.splitlines() if line.strip()]


def check_record(name: str, status: str, output: str) -> dict:
    lines = [line.replace(str(ROOT) + "/", "") for line in clean(output)]
    detail = [line.strip() for line in lines if not re.match(r"^\s*✓", line)]
    if status == "PASS" and any("⚠" in line for line in lines):
        status = "WARN"
    return {"stage": "preflight", "check": name, "status": status, "detail": detail[:40]}


def swift_test_record(log: str, exit_code: int, filter_regex: str) -> dict:
    lines = clean(log)
    record: dict = {"stage": "swift-test", "filter": filter_regex, "exit": exit_code}
    summary = None
    for line in lines:
        m = RUN_SUMMARY.search(line)
        if m:
            summary = m
    issues, failed, skipped, compile_errors, crashes = [], [], [], [], []
    for i, line in enumerate(lines):
        if m := ISSUE.match(line):
            message = [m.group(5)] + [l.strip() for l in lines[i + 1:i + 4] if not re.match(r"^\S*\s*(Test|Suite) ", l)]
            issues.append({"test": m.group(1), "file": m.group(2), "line": int(m.group(3)), "message": " ".join(message)[:400]})
        elif m := TEST_FAILED.match(line):
            failed.append(m.group(1))
        elif m := TEST_SKIPPED.match(line):
            skipped.append(m.group(1))
        elif m := COMPILE_ERROR.match(line):
            compile_errors.append({"file": m.group(1), "line": int(m.group(2)), "message": m.group(4)})
        elif CRASH.search(line):
            crashes.append(line.strip()[:300])
    if summary:
        record.update(tests=int(summary.group(1)), suites=int(summary.group(2)),
                      seconds=float(summary.group(4)), issues_count=int(summary.group(5) or 0))
    else:
        record.update(tests=0)
    record.update(failed_tests=sorted(set(failed)), issues=issues[:50], skipped=sorted(set(skipped)),
                  compile_errors=compile_errors[:50], crashes=crashes[:10])
    if compile_errors:
        status, why = "FAIL", "build failed"
    elif exit_code != 0 or failed or issues or crashes:
        status, why = "FAIL", "tests failed" if (failed or issues) else "swift test exited %d" % exit_code
    elif not summary or record["tests"] == 0 or any(NO_MATCH.search(l) for l in lines):
        # `swift test --filter` exits 0 when nothing matched: never a pass.
        status, why = "FAIL", "no tests ran"
    elif record["tests"] <= len(record["skipped"]):
        status, why = "FAIL", "every test was skipped"
    else:
        status, why = "PASS", ""
    record["status"] = status
    if why:
        record["why"] = why
    if status == "FAIL" and not (failed or issues or compile_errors or crashes):
        record["tail"] = lines[-30:]
    return record


def stage_record(name: str, exit_code: int, log: str) -> dict:
    record = {"stage": name, "status": "PASS" if exit_code == 0 else "FAIL", "exit": exit_code}
    if exit_code != 0:
        record["tail"] = clean(log)[-30:]
    return record


def proofs_record(base: str) -> dict:
    """What `Scripts/verify.py run --changed` would run; gate does not run proofs."""
    import importlib.util
    record = {"stage": "proofs", "status": "NOT-RUN",
              "run": "Scripts/verify.py run --changed --base %s" % base}
    try:
        spec = importlib.util.spec_from_file_location("rv_verify", ROOT / "Scripts" / "verify.py")
        verify = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(verify)  # type: ignore[union-attr]
        data = verify.load_data()
        files = verify.changed_files(base)
        record["rows"] = [row["id"] for row in verify.touched_rows(data["rows"], files)]
        record["unledgered"] = [m for m, e in verify.unledgered_touched(data, files) if e.get("kind") == "gap"]
    except SystemExit as exc:  # changed_files exits when git cannot diff
        record["error"] = str(exc)
    except Exception as exc:  # report, never hide
        record["error"] = "%s: %s" % (type(exc).__name__, exc)
    return record


def verdict_record(records: list[dict]) -> dict:
    ran = [r for r in records if r.get("status") != "NOT-RUN" and "verdict" not in r]
    failed = [r.get("check") or r.get("stage") for r in ran if r.get("status") == "FAIL"]
    warned = [r.get("check") or r.get("stage") for r in ran if r.get("status") == "WARN"]
    tests = sum(r.get("tests", 0) for r in ran if r.get("stage") == "swift-test")
    not_run = []
    for r in records:
        if r.get("status") == "NOT-RUN":
            item = {"stage": r.get("stage")}
            for key in ("rows", "unledgered", "run", "why"):
                if r.get(key):
                    item[key] = r[key]
            not_run.append(item)
    if failed:
        verdict = "FAIL"
    elif tests == 0 and not any(r.get("stage") not in ("preflight", "swift-test") for r in ran):
        verdict = "FAIL"
        failed = ["no tests ran"]
    elif any(item["stage"] == "module-tests" for item in not_run):
        verdict = "PARTIAL"  # gate.sh --area: green, but not the module's tests
    else:
        verdict = "PASS"
    out = {"verdict": verdict, "level": "L1" if verdict == "PASS" else None, "failed": failed,
           "warnings": warned, "tests": tests, "not_run": not_run,
           "note": "A gate PASS is VERIFY.md L1 (builds, unit and corpus tests). It proves no CLI behaviour; "
                   "T1+ changes still need the proofs listed under not_run and an independent verifier."}
    return out


# ─── self-test ────────────────────────────────────────────────────────────────

def self_test() -> int:
    failures = 0

    def expect(what: str, got, want) -> None:
        nonlocal failures
        if got != want:
            print("gate-report self-test: %s: got %r, want %r" % (what, got, want), file=sys.stderr)
            failures += 1

    ok = "\x1b[32m✔\x1b[0m Test a() passed after 0.1 seconds.\n✔ Test run with 2 tests in 1 suite passed after 0.2 seconds.\n"
    expect("pass", swift_test_record(ok, 0, "X")["status"], "PASS")
    expect("pass count", swift_test_record(ok, 0, "X")["tests"], 2)
    expect("no match", swift_test_record("No matching test cases were run\n", 0, "X")["status"], "FAIL")
    expect("no summary", swift_test_record("✔ Test a() passed after 0.1 seconds.\n", 0, "X")["why"], "no tests ran")
    bad = ("✘ Test b() recorded an issue at FooTests.swift:12:5: Expectation failed: (x → 1) == 2\n"
           "✘ Test b() failed after 0.1 seconds with 1 issue.\n"
           "✘ Test run with 2 tests in 1 suite failed after 0.2 seconds with 1 issue.\n")
    r = swift_test_record(bad, 1, "X")
    expect("fail status", r["status"], "FAIL")
    expect("failed test", r["failed_tests"], ["b()"])
    expect("issue file", (r["issues"][0]["file"], r["issues"][0]["line"]), ("FooTests.swift", 12))
    r = swift_test_record("/x/Sources/A/B.swift:3:9: error: cannot find 'y' in scope\n", 1, "X")
    expect("compile error", (r["status"], r["why"], r["compile_errors"][0]["line"]), ("FAIL", "build failed", 3))
    skipped = "➜ Test a() skipped.\n✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n"
    expect("all skipped", swift_test_record(skipped, 0, "X")["why"], "every test was skipped")
    cancelled = ('➜ Test a() was cancelled after 0.1 seconds: "needs root"\n'
                 "✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n")
    expect("cancelled is skipped", swift_test_record(cancelled, 0, "X")["skipped"], ["a()"])
    expect("crash", swift_test_record(ok + "Fatal error: boom\n", 0, "X")["status"], "FAIL")
    expect("warn", check_record("c", "PASS", "  \x1b[0;33m⚠ x\x1b[0m\n")["status"], "WARN")
    expect("check fail detail", check_record("c", "FAIL", "  ✗ bad (1 match)\n    a.swift:1: x\n")["detail"],
           ["✗ bad (1 match)", "a.swift:1: x"])
    v = verdict_record([{"stage": "preflight", "check": "a", "status": "PASS"},
                        {"stage": "swift-test", "status": "PASS", "tests": 3},
                        {"stage": "proofs", "status": "NOT-RUN", "rows": ["NEVER-01"]}])
    expect("verdict pass", (v["verdict"], v["level"], v["not_run"][0]["rows"]), ("PASS", "L1", ["NEVER-01"]))
    v = verdict_record([{"stage": "preflight", "check": "a", "status": "PASS"}])
    expect("verdict without tests", v["verdict"], "FAIL")
    v = verdict_record([{"stage": "preflight", "check": "a", "status": "FAIL"},
                        {"stage": "swift-test", "status": "PASS", "tests": 3}])
    expect("verdict fail", (v["verdict"], v["failed"]), ("FAIL", ["a"]))
    partial = {"stage": "module-tests", "status": "NOT-RUN", "why": "--area egress"}
    v = verdict_record([{"stage": "swift-test", "status": "PASS", "tests": 3}, partial])
    expect("partial run", (v["verdict"], v["level"]), ("PARTIAL", None))
    v = verdict_record([{"stage": "swift-test", "status": "FAIL", "tests": 3}, partial])
    expect("partial run that fails", (v["verdict"], v["failed"]), ("FAIL", ["swift-test"]))
    if failures:
        return 1
    print("gate-report self-test: ok", file=sys.stderr)
    return 0


def main(argv: list[str]) -> int:
    if not argv or argv[0] in ("-h", "--help"):
        print(__doc__)
        return 0 if argv else 2
    cmd, rest = argv[0], argv[1:]
    if cmd == "--self-test":
        return self_test()
    if cmd == "check" and len(rest) == 2:
        emit(check_record(rest[0], rest[1], sys.stdin.read()))
    elif cmd == "swift-test" and len(rest) == 3:
        emit(swift_test_record(Path(rest[0]).read_text(errors="replace"), int(rest[1]), rest[2]))
    elif cmd == "stage" and len(rest) == 3:
        log = Path(rest[2]).read_text(errors="replace") if Path(rest[2]).exists() else ""
        emit(stage_record(rest[0], int(rest[1]), log))
    elif cmd == "proofs" and len(rest) == 1:
        emit(proofs_record(rest[0]))
    elif cmd == "verdict" and len(rest) == 1:
        records = [json.loads(l) for l in Path(rest[0]).read_text().splitlines() if l.strip()]
        out = verdict_record(records)
        emit(out)
        return 1 if out["verdict"] == "FAIL" else 0
    else:
        print(__doc__, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
