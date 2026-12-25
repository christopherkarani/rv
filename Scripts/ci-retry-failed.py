#!/usr/bin/env python3
"""Scripts/ci-retry-failed.py NAME XUNIT_DIR -- COMMAND [ARG...]

Runs a `swift test` COMMAND (optionally behind Scripts/ci-watchdog.sh) with
`--xunit-output`. If it fails, the failed tests named in the xUnit files
run once more, alone, with `--skip-build`. When every one of them passes
the second time the step passes, with a ::warning naming each test as
flaky so it can go on Scripts/ci-timing-tests.txt or get fixed. "Passes"
means the second run's xUnit file names the test and it was not skipped or
cancelled: `swift test` also exits 0 when no test matched.

No second chance when the first run left no xUnit file (a crash, a
watchdog kill, a build error), when it names no failed test, or when more
than RV_CI_RETRY_MAX (default 8) tests failed: that is a real break, and
the first run's exit status stands. Only the named tests are re-run, so a
deterministic failure fails twice and stays red.

Never a second chance when a failed test is in a decision module
(NO_RETRY_MODULES): an allow or deny that changes from run to run is a bug
in rv's verdict, not runner noise, so the first red stands. A timing-bound
test in those modules goes on Scripts/ci-timing-tests.txt like any other;
RETRY_SUITES names the few suites there that check no verdict and keep the
second chance.
"""
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
from pathlib import Path


def test_cases(xunit_dir: Path, run: str) -> list[ET.Element] | None:
    """Every testcase in the xUnit files of `run`; None when there is none to read."""
    files = sorted(xunit_dir.glob(f"{run}*.xml"))
    if not files:
        return None
    try:
        return [case for f in files for case in ET.parse(f).iter("testcase")]
    except ET.ParseError:
        return None


def test_id(case: ET.Element) -> tuple[str, str]:
    return case.get("classname", ""), case.get("name", "")


def failed_tests(xunit_dir: Path) -> list[tuple[str, str]] | None:
    cases = test_cases(xunit_dir, "first")
    if cases is None:
        return None
    return sorted({test_id(c) for c in cases if c.find("failure") is not None or c.find("error") is not None})


# A test that cancels itself (Test.cancel) is a plain pass in the xUnit file;
# only the console names it.
CANCELLED = re.compile(r"^\W*Test .* was cancelled after ", re.M)
COLOUR = re.compile(r"\x1b\[[0-9;]*m")


def not_passed(xunit_dir: Path, tests: list[tuple[str, str]]) -> list[tuple[str, str]]:
    """The tests the second run does not report as run and passed."""
    cases = test_cases(xunit_dir, "retry") or []
    passed = {test_id(c) for c in cases if len(c) == 0}
    other = {test_id(c) for c in cases if len(c) > 0}  # <failure>, <error> or <skipped>
    return [t for t in tests if t not in passed or t in other]


# Test modules whose failures are verdicts: retrying one could pass an
# allow/deny that only holds some of the time. RVServiceTests is rvd's own
# door (lean, observe, secrets), RVDomainTests the verdict types and the shell
# parser, RVHooksTests what each host is told.
NO_RETRY_MODULES = ("RVEngineTests", "RVPacksTests", "RVPolicyTests", "RVCorpusTests",
                    "RVServiceTests", "RVDomainTests", "RVHooksTests")
# Suites in those modules that decide nothing. Listed here, not the verdict
# suites there, so a new suite gets no retry until someone says why it may.
RETRY_SUITES = {
    "RVServiceTests.RVDHealthTests",  # rvd's stall and uptime log, timed against the wall clock
}


def decision_tests(failed: list[tuple[str, str]]) -> list[str]:
    return [f"{c}/{n}" for c, n in failed
            if c.split(".", 1)[0] in NO_RETRY_MODULES and ".".join(c.split(".")[:2]) not in RETRY_SUITES]


def filter_for(classname: str, name: str) -> str:
    # Swift Testing IDs are Module.Suite/Inner/func(labels:); XCTest's are
    # Module.Class/testName. xUnit writes the class path with dots, so
    # accept either separator between the parts.
    parts = [p for p in classname.split(".") if p] + [name]
    return "[./]".join(re.escape(p) for p in parts)


def retry_argv(argv: list[str], pattern: str, xunit: Path) -> list[str]:
    out, i = [], 0
    while i < len(argv):
        if argv[i] == "--filter" and i + 1 < len(argv):
            i += 2  # the narrower filter below replaces the job's own
            continue
        if argv[i] == "--xunit-output" and i + 1 < len(argv):
            i += 2
            continue
        out.append(argv[i])
        i += 1
    if "--skip-build" not in out:
        out.insert(out.index("test") + 1, "--skip-build")
    return out + ["--filter", pattern, "--xunit-output", str(xunit)]


def main() -> int:
    args = sys.argv[1:]
    if len(args) < 4 or args[2] != "--" or "test" not in args[3:]:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    name, xunit_dir, command = args[0], Path(args[1]), args[3:]
    xunit_dir.mkdir(parents=True, exist_ok=True)
    for old in xunit_dir.glob("*.xml"):
        old.unlink()

    first = subprocess.call(command + ["--xunit-output", str(xunit_dir / "first.xml")])
    sys.stdout.flush()
    if first == 0:
        return 0

    failed = failed_tests(xunit_dir)
    limit = int(os.environ.get("RV_CI_RETRY_MAX", "8"))
    if not failed:
        print(f"ci-retry: {name} failed (exit {first}) with no failed test in its xUnit output (crash, watchdog or build); no retry")
        return first
    decisions = decision_tests(failed)
    if decisions:
        print(f"ci-retry: {name}: decision test(s) failed; no retry (a verdict that flips is a bug):")
        for n in decisions:
            print(f"  {n}")
        return first
    if len(failed) > limit:
        print(f"ci-retry: {name}: {len(failed)} tests failed (more than {limit}); no retry")
        return first

    names = [f"{c}/{n}" for c, n in failed]
    print(f"::group::ci-retry: {name}: running {len(failed)} failed test(s) once more")
    for n in names:
        print(f"  {n}")
    print("::endgroup::", flush=True)
    pattern = "|".join(filter_for(c, n) for c, n in failed)
    # To a file, not a pipe: test children that outlive the runner hold a pipe open.
    log = xunit_dir / "retry.log"
    with open(log, "wb") as out:
        second = subprocess.call(retry_argv(command, pattern, xunit_dir / "retry.xml"), stdout=out, stderr=out)
    said = log.read_text(encoding="utf-8", errors="replace")
    print(said, end="", flush=True)
    if second != 0:
        print(f"ci-retry: {name}: still failing on the second run (exit {second})")
        return second
    missing = failed if CANCELLED.search(COLOUR.sub("", said)) else not_passed(xunit_dir, failed)
    if missing:
        print(f"ci-retry: {name}: the second run did not run these to a pass, so the first failure stands:")
        for c, n in missing:
            print(f"  {c}/{n}")
        return first
    for n in names:
        print(f"::warning title=flaky test (passed on retry)::{name}: {n} failed, then passed alone. "
              "Fix it or add it to Scripts/ci-timing-tests.txt.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
