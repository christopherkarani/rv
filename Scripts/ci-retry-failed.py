#!/usr/bin/env python3
"""Scripts/ci-retry-failed.py NAME XUNIT_DIR -- COMMAND [ARG...]

Runs a `swift test` COMMAND (optionally behind Scripts/ci-watchdog.sh) with
`--xunit-output`. If it fails, the failed tests named in the xUnit files
run once more, alone, with `--skip-build`. When every one of them passes
the second time the step passes, with a ::warning naming each test as
flaky so it can go on Scripts/ci-timing-tests.txt or get fixed.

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


def failed_tests(xunit_dir: Path) -> list[tuple[str, str]] | None:
    files = sorted(xunit_dir.glob("first*.xml"))
    if not files:
        return None
    failed = []
    for f in files:
        try:
            tree = ET.parse(f)
        except ET.ParseError:
            return None
        for case in tree.iter("testcase"):
            if case.find("failure") is not None or case.find("error") is not None:
                failed.append((case.get("classname", ""), case.get("name", "")))
    return sorted(set(failed))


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
    second = subprocess.call(retry_argv(command, pattern, xunit_dir / "retry.xml"))
    sys.stdout.flush()
    if second != 0:
        print(f"ci-retry: {name}: still failing on the second run (exit {second})")
        return second
    for n in names:
        print(f"::warning title=flaky test (passed on retry)::{name}: {n} failed, then passed alone. "
              "Fix it or add it to Scripts/ci-timing-tests.txt.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
