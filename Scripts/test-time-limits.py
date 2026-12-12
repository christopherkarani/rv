#!/usr/bin/env python3
"""Scripts/test-time-limits.py [REPO_ROOT]

Fails when a suite in the IPC/daemon test targets that waits on something
real (sockets, subprocesses, tasks, continuations, sleeps) has no
`.timeLimit` in its `@Suite` attribute.

Why: a hung test in those targets stalls its whole test product, and
`swift test` block-buffers each product's output, so CI's watchdog
(Scripts/ci-watchdog.sh, 1800 s) kills the job with no test named. With a
suite time limit Swift Testing records "time limit exceeded" against the
one test and cancels it. Swift Testing 6.4 has no package-wide default
(`Configuration.defaultTestTimeLimit` is not settable from `swift test`),
so each suite carries its own.

Not wired into preflight. Exit 0 when every such suite has a limit, 1 with
the list otherwise.
"""

import pathlib
import re
import sys

TARGETS = ("Tests/RVIPCTests", "Tests/RVServiceTests", "Tests/RVJudgePoolTests")

# A file that matches this does real waiting; one that does not holds only
# value tests, which cannot hang and need no limit.
WAITS = re.compile(
    r"socket\(|\bProcess\(\)|posix_spawn|\.run\(\)|Task\.sleep|withCheckedContinuation"
    r"|withUnsafeContinuation|AsyncStream|UnixSocket|ServiceServer|ServiceClient"
    r"|connect\(|waitpid|DispatchSemaphore|Task \{"
)

# Suites that are allowed to run without a limit, with the reason.
EXEMPT = {
    "LayaEvalHarnessTests": "opt-in model eval (RV_LAYA_EVAL=1); runs as long as the eval set",
}

DECL = re.compile(
    r"^(@Suite(?:\(.*\))?\s+)?(?:@MainActor\s+)?"
    r"(?:(?:private|fileprivate|internal|public|final)\s+)*(?:struct|class|enum|actor)\s+(\w+)"
)


def suites_without_limit(path: pathlib.Path):
    lines = path.read_text(encoding="utf-8").split("\n")
    i = 0
    while i < len(lines):
        match = DECL.match(lines[i])
        if not match:
            i += 1
            continue
        end = i + 1
        while end < len(lines) and not lines[end].startswith("}"):
            end += 1
        name = match.group(2)
        if "@Test" in "\n".join(lines[i : end + 1]) and name not in EXEMPT:
            attribute = match.group(1) or ""
            above = i - 1
            while above >= 0 and lines[above].strip() == "":
                above -= 1
            if not attribute and above >= 0 and lines[above].startswith("@Suite"):
                attribute = lines[above]
            if ".timeLimit(" not in attribute:
                yield i + 1, name
        i = end + 1


def main() -> int:
    root = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else ".")
    missing = []
    for target in TARGETS:
        for path in sorted((root / target).rglob("*.swift")):
            if not WAITS.search(path.read_text(encoding="utf-8")):
                continue
            for line, name in suites_without_limit(path):
                missing.append(f"{path.relative_to(root)}:{line}: {name}")
    if missing:
        print("test-time-limits: suites that wait on something real need @Suite(.timeLimit(...)):")
        for entry in missing:
            print(f"  {entry}")
        return 1
    print("test-time-limits: ok")
    return 0


if __name__ == "__main__":
    sys.exit(main())
