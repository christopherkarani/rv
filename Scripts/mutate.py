#!/usr/bin/env python3
"""Scripts/mutate.py: mutation testing for rv's decision core.

Each mutant is one small, deliberate bug in a module's sources: a deny that
becomes an allow, a negated condition, a dropped early return. The script
builds every mutant and runs the module's filtered tests against it.

  killed     a test failed (or the run timed out): some test pins this code
  survived   every test passed: nothing pins this line, which is a gap
  unviable   the mutant did not compile (not counted in the score)

A surviving mutant on a deny or fail-closed path is the finding that
matters: it is a place where rv could start allowing a command and no test
would notice. Fix it by adding a test (or a corpus row) that kills it, never
by deleting the code it mutates. See docs/mutation-testing.md.

  Scripts/mutate.py list   [--module RVEngine]          mutants, no build
  Scripts/mutate.py run    [--module RVEngine] [options] build and test them
  Scripts/mutate.py merge  shard*.json --out all.json    combine CI shard reports

Selection options (list and run):
  --module M         RVEngine (default), RVPacks or RVPolicy; see MODULES
  --files GLOB       only source files matching GLOB (repeatable)
  --operators A,B    only these operators (default: all; see OPERATORS)
  --changed-since R  only mutants on lines changed since git ref R
  --shard K/N        the K-th of N interleaved slices (1-based), for CI matrices
  --max-mutants N    a deterministic sample of at most N (after sharding)
  --seed S           sample seed (default 0)

Run options:
  --out FILE         JSON report (default .build/mutation/<module>.json)
  --summary FILE     append a Markdown summary (CI passes $GITHUB_STEP_SUMMARY)
  --swift BIN        swift executable (default: swift on PATH)
  --budget-minutes M stop starting new mutants after M minutes (default none)
  --stop-at EPOCH    start no mutant that would likely end after this Unix
                     time (estimate: the slowest mutant so far, or the
                     baseline test time plus a build); for a job time cap
  --known-survivors R  a mutant matching a survivor in report R (same file,
                     operator, original and mutated text; any line) is
                     "known", not new (repeatable)
  --fail-on-survivor exit 1 when any mutant survives that is not known
                     (default: report only)
  --annotate         print a GitHub ::error annotation at each new survivor

The JSON report (schema 1) lists every mutant with file, line, column,
operator, the original and mutated text, its status and the tests that
killed it; "survivors" repeats the survived ones; "testsThatNeverKilled"
lists tests that ran against every mutant and failed none (only when the
run covered every selected mutant, since a sample cannot show that).

Exit status: 0 done (survivors are reported, not failed, unless
--fail-on-survivor); 1 survivors with --fail-on-survivor; 2 the unmutated
baseline failed to build or pass, so nothing was measured.
Stdlib only, Python 3.8+.
"""
from __future__ import annotations

import argparse
import datetime
import fnmatch
import hashlib
import json
import os
import random
import re
import signal
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET
from dataclasses import asdict, dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Which tests judge each module's mutants. A test target belongs here when it
# exercises the module's decisions directly; slow or IPC-bound targets stay
# out so one mutant costs one build plus seconds of tests.
MODULES: dict[str, dict] = {
    "RVEngine": {
        "sources": "Sources/RVEngine",
        "filter": ["RVEngineTests", "RVCorpusTests"],
    },
    "RVPacks": {
        "sources": "Sources/RVPacks",
        "filter": ["RVPacksTests", "RVCorpusTests"],
    },
    "RVPolicy": {
        "sources": "Sources/RVPolicy",
        "filter": ["RVPolicyTests"],
    },
}


# ─── Operators ───────────────────────────────────────────────────────────────

@dataclass
class Mutant:
    file: str           # repo-relative path
    line: int           # 1-based
    column: int         # 1-based, where the change starts
    operator: str
    original: str       # the source text replaced
    mutated: str        # what replaced it
    start: int          # byte offset in the file text (str index)
    end: int
    id: str = ""
    status: str = "pending"
    killedBy: list = field(default_factory=list)
    seconds: float = 0.0
    known: bool = False  # survived, and a --known-survivors report has it

    def key(self) -> tuple:
        return (self.file, self.operator, self.original, self.mutated)

    def public(self) -> dict:
        d = asdict(self)
        d.pop("start")
        d.pop("end")
        return d


# In priority order: a run with a time budget spends it on the first ones.
OPERATORS = {
    "deny-to-allow": "a .deny(...) verdict becomes an allow (.allow / outcome .plain)",
    "indeterminate-to-allow": "an .indeterminate(...) verdict becomes an allow",
    "drop-early-return": "a one-line `if ... { return ... }` never fires; a "
                         "non-binding `guard ... else { return ... }` always passes",
    "negate-guard": "`guard C else` becomes `guard !(C) else` (non-binding)",
    "flip-bool-return": "`return true` becomes `return false` and back",
    "negate-if": "`if C {` becomes `if !(C) {` (single non-binding condition)",
    "and-or": "`&&` becomes `||` and back",
    "flip-equality": "`==` becomes `!=` and back",
}

# Conditions a negation can wrap without breaking Swift syntax: no optional
# binding, pattern match, condition list, availability check or closure.
_UNWRAPPABLE = re.compile(r"\b(let|var|case)\b|,|#available|#unavailable|\{|\bawait\b|\btry\b")


def _code_mask(text: str) -> list[bool]:
    """True for each character of `text` that is code: not inside a comment,
    a string literal (incl. multi-line and raw strings) or a regex literal
    we can recognise. Conservative: anything unsure is masked out."""
    mask = [True] * len(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j == -1 else j
            for k in range(i, j):
                mask[k] = False
            i = j
            continue
        if text.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if text.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif text.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            for k in range(i, j):
                mask[k] = False
            i = j
            continue
        if c == "#" and re.match(r'#+"', text[i:i + 8]):
            hashes = len(re.match(r"#+", text[i:]).group(0))
            opener = "#" * hashes + '"'
            triple = text.startswith(opener + '""', i)
            close = ('"""' if triple else '"') + "#" * hashes
            j = text.find(close, i + len(opener) + (2 if triple else 0))
            j = n if j == -1 else j + len(close)
            for k in range(i, j):
                mask[k] = False
            i = j
            continue
        if c == '"':
            if text.startswith('"""', i):
                j = text.find('"""', i + 3)
                j = n if j == -1 else j + 3
            else:
                j = i + 1
                depth = 0  # \( ... ) interpolation nesting
                while j < n:
                    if text[j] == "\\" and j + 1 < n:
                        if text[j + 1] == "(":
                            depth += 1
                            j += 2
                            continue
                        j += 2
                        continue
                    if depth and text[j] == ")":
                        depth -= 1
                    elif not depth and text[j] == '"':
                        j += 1
                        break
                    elif text[j] == "\n":
                        break
                    j += 1
            for k in range(i, j):
                mask[k] = False
            i = j
            continue
        i += 1
    return mask


def _balanced_close(text: str, open_idx: int) -> int | None:
    """Index just past the `)` matching text[open_idx] == '('."""
    depth = 0
    mask = _code_mask(text[open_idx:open_idx + 20000])
    for k, ch in enumerate(text[open_idx:open_idx + 20000]):
        if not mask[k]:
            continue
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
            if depth == 0:
                return open_idx + k + 1
    return None


def _line_col(text: str, idx: int) -> tuple[int, int]:
    line = text.count("\n", 0, idx) + 1
    col = idx - (text.rfind("\n", 0, idx) + 1) + 1
    return line, col


def _line_at(text: str, idx: int) -> tuple[int, int]:
    s = text.rfind("\n", 0, idx) + 1
    e = text.find("\n", idx)
    return s, (len(text) if e == -1 else e)


def _is_pattern_context(text: str, idx: int) -> bool:
    """`case .deny(let d, _):` and `if case .deny = x` are patterns, not
    verdicts; mutating them tests nothing about what rv returns."""
    s, _ = _line_at(text, idx)
    before = text[s:idx]
    return bool(re.search(r"\bcase\b", before)) or before.rstrip().endswith("~=")


def _allow_for(text: str, idx: int) -> str:
    """The allow spelling for the verdict type at idx: EvaluationOutcome has
    .plain, Decision has .allow. Decided from the nearest label; a wrong
    guess fails to compile and is recorded as unviable, never as a kill."""
    s, _ = _line_at(text, idx)
    before = text[max(0, s - 200):idx]
    return ".plain" if re.search(r"outcome:\s*$", before) else ".allow"


def _balanced(cond: str) -> bool:
    """Brackets in `cond` (ignoring string contents) close in order, so the
    regex did not cut a condition at a trailing closure's `{`."""
    stack, pairs = [], {")": "(", "]": "["}
    mask = _code_mask(cond)
    for k, ch in enumerate(cond):
        if not mask[k]:
            continue
        if ch in "([":
            stack.append(ch)
        elif ch in ")]":
            if not stack or stack.pop() != pairs[ch]:
                return False
    return not stack


def _kw(text: str, m: re.Match) -> int:
    """Index of the `if`/`guard` keyword in a line match."""
    return m.start() + re.search(r"\b(?:if|guard)\b", m.group(0)).start()


def find_mutants(rel: str, text: str) -> list[Mutant]:
    mask = _code_mask(text)
    out: list[Mutant] = []

    def add(op: str, start: int, end: int, replacement: str, anchor: int | None = None) -> None:
        # `anchor` is the keyword that makes this code (the `if`/`guard`);
        # without one the whole replaced span must be code.
        if anchor is not None:
            if not mask[anchor]:
                return
        elif not all(mask[start:end]):
            return
        line, col = _line_col(text, start)
        out.append(Mutant(rel, line, col, op, text[start:end], replacement, start, end))

    # deny-to-allow / indeterminate-to-allow: a verdict constructor, possibly
    # spanning lines, becomes an allow of the same type.
    for op, word in (("deny-to-allow", "deny"), ("indeterminate-to-allow", "indeterminate")):
        for m in re.finditer(r"(?<![\w.])\.%s\(" % word, text):
            if not mask[m.start()] or _is_pattern_context(text, m.start()):
                continue
            close = _balanced_close(text, m.end() - 1)
            if close is None:
                continue
            add(op, m.start(), close, _allow_for(text, m.start()), anchor=m.start())

    for m in re.finditer(r"^[ \t]*(?:\}[ \t]*else[ \t]+)?if[ \t]+(.+?)[ \t]*\{[ \t]*return\b[^\n]*\}[ \t]*$",
                         text, re.M):
        cond_s, cond_e = m.span(1)
        # A bound name (`if let x = y { return x }`) is used in the body, so
        # replacing the condition cannot compile; skip it rather than spend a build.
        if _balanced(m.group(1)) and not re.search(r"\b(let|var|case)\b", m.group(1)):
            add("drop-early-return", cond_s, cond_e, "false", anchor=_kw(text, m))
    for m in re.finditer(r"^[ \t]*guard[ \t]+(.+?)[ \t]+else[ \t]*\{[ \t]*return\b[^\n]*\}[ \t]*$",
                         text, re.M):
        cond_s, cond_e = m.span(1)
        cond = m.group(1)
        if _balanced(cond) and not _UNWRAPPABLE.search(cond):
            add("drop-early-return", cond_s, cond_e, "true", anchor=_kw(text, m))

    for m in re.finditer(r"^[ \t]*(?:\}[ \t]*else[ \t]+)?if[ \t]+(.+?)[ \t]*\{[ \t]*(?:$|[^\n]*\}[ \t]*$)",
                         text, re.M):
        cond_s, cond_e = m.span(1)
        cond = m.group(1)
        if _balanced(cond) and not _UNWRAPPABLE.search(cond):
            add("negate-if", cond_s, cond_e, "!(%s)" % cond, anchor=_kw(text, m))
    for m in re.finditer(r"^[ \t]*guard[ \t]+(.+?)[ \t]+else\b", text, re.M):
        cond_s, cond_e = m.span(1)
        cond = m.group(1)
        if _balanced(cond) and not _UNWRAPPABLE.search(cond):
            add("negate-guard", cond_s, cond_e, "!(%s)" % cond, anchor=_kw(text, m))

    for m in re.finditer(r"(?<=[\s)\]\w])(==|!=)(?=\s)", text):
        add("flip-equality", m.start(), m.end(), "!=" if m.group(1) == "==" else "==")
    for m in re.finditer(r"(?<=\s)(&&|\|\|)(?=\s)", text):
        add("and-or", m.start(), m.end(), "||" if m.group(1) == "&&" else "&&")
    for m in re.finditer(r"\breturn[ \t]+(true|false)\b", text):
        s = m.start(1)
        add("flip-bool-return", s, m.end(1), "false" if m.group(1) == "true" else "true")

    # Skip lines that opt out, e.g. logging or debug-only code:  // mutate:skip
    skip_lines = {i + 1 for i, ln in enumerate(text.splitlines()) if "mutate:skip" in ln}
    out = [mu for mu in out if mu.line not in skip_lines]
    for mu in out:
        key = f"{mu.file}:{mu.line}:{mu.column}:{mu.operator}:{mu.original}"
        mu.id = hashlib.sha1(key.encode()).hexdigest()[:10]
    out.sort(key=lambda mu: (mu.line, mu.column, mu.operator))
    return out


# ─── Selection ───────────────────────────────────────────────────────────────

def changed_lines(ref: str, paths: list[str]) -> dict[str, set[int]]:
    diff = subprocess.run(
        ["git", "diff", "--unified=0", "--no-color", f"{ref}...HEAD", "--", *paths],
        cwd=ROOT, capture_output=True, text=True, check=True,
    ).stdout
    out: dict[str, set[int]] = {}
    current = None
    for ln in diff.splitlines():
        if ln.startswith("+++ "):
            current = ln[6:] if ln.startswith("+++ b/") else None
        elif ln.startswith("@@") and current:
            m = re.search(r"\+(\d+)(?:,(\d+))?", ln)
            if m:
                start, count = int(m.group(1)), int(m.group(2) or 1)
                out.setdefault(current, set()).update(range(start, start + count))
    return out


def select(args) -> tuple[dict, list[Mutant]]:
    module = MODULES[args.module]
    src = ROOT / module["sources"]
    files = sorted(p for p in src.rglob("*.swift"))
    if args.files:
        files = [p for p in files if any(fnmatch.fnmatch(str(p.relative_to(ROOT)), g) for g in args.files)]
    ops = set(args.operators.split(",")) if args.operators else set(OPERATORS)
    unknown = ops - set(OPERATORS)
    if unknown:
        sys.exit(f"mutate: unknown operator(s) {sorted(unknown)}; known: {sorted(OPERATORS)}")
    mutants: list[Mutant] = []
    for p in files:
        rel = str(p.relative_to(ROOT))
        mutants += [m for m in find_mutants(rel, p.read_text(encoding="utf-8")) if m.operator in ops]
    if args.changed_since:
        touched = changed_lines(args.changed_since, [module["sources"]])
        mutants = [m for m in mutants if m.line in touched.get(m.file, set())]
    if args.shard:
        k, n = (int(x) for x in args.shard.split("/"))
        if not 1 <= k <= n:
            sys.exit("mutate: --shard K/N needs 1 <= K <= N")
        mutants = [m for i, m in enumerate(mutants) if i % n == k - 1]
    if args.max_mutants is not None and len(mutants) > args.max_mutants:
        rng = random.Random(args.seed)
        keep = set(id(m) for m in rng.sample(mutants, args.max_mutants))
        mutants = [m for m in mutants if id(m) in keep]
    return module, mutants


# ─── Running ─────────────────────────────────────────────────────────────────

class Interrupted(Exception):
    pass


def _on_signal(signum, _frame):
    raise Interrupted(f"signal {signum}")


def _run(cmd: list[str], timeout: float, log: Path) -> tuple[int | None, float]:
    """Run cmd in its own process group; None return code means timed out."""
    started = time.monotonic()
    with log.open("w") as fh:
        proc = subprocess.Popen(cmd, cwd=ROOT, stdout=fh, stderr=subprocess.STDOUT,
                                start_new_session=True)
        try:
            code = proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            code = None
        except BaseException:
            os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            raise
    return code, time.monotonic() - started


def _timing_tests() -> list[str]:
    """Scripts/ci-timing-tests.txt: wall-clock tests a loaded runner can miss
    while the code is fine. They neither redden the baseline nor kill a mutant."""
    path = ROOT / "Scripts" / "ci-timing-tests.txt"
    if not path.exists():
        return []
    lines = (ln.strip() for ln in path.read_text().splitlines())
    return [ln for ln in lines if ln and not ln.startswith("#")]


def _test_cmd(swift: str, module: dict, xunit: Path) -> list[str]:
    pattern = "|".join(f"{t}\\." for t in module["filter"])
    skip = ["--skip", "|".join(timing)] if (timing := _timing_tests()) else []
    return [swift, "test", "--skip-build", "--filter", pattern, *skip, "--xunit-output", str(xunit)]


def _xunit_results(xunit: Path) -> tuple[set[str], set[str]] | None:
    """(all test ids, failed test ids) from SwiftPM's xUnit files; Swift
    Testing writes `<stem>-swift-testing.xml` beside the XCTest file."""
    files = sorted(xunit.parent.glob(xunit.stem + "*.xml"))
    if not files:
        return None
    seen, failed = set(), set()
    for f in files:
        try:
            tree = ET.parse(f)
        except ET.ParseError:
            return None
        for case in tree.iter("testcase"):
            tid = f"{case.get('classname', '')}/{case.get('name', '')}"
            seen.add(tid)
            if case.find("failure") is not None or case.find("error") is not None:
                failed.add(tid)
    return seen, failed


_STDOUT_FAIL = re.compile(r"(?:✘|\[FAIL\]|Test Case ')\s*(?:Test\s+)?(.+?)(?:' failed|\s+failed after|\s+recorded an issue)")


def _stdout_failures(log: Path) -> set[str]:
    out = set()
    for ln in log.read_text(errors="replace").splitlines():
        m = _STDOUT_FAIL.search(ln)
        if m:
            out.add(m.group(1).strip())
    return out


def _print_failures(log: Path) -> None:
    """The failing tests and the log's tail, so a CI run that keeps no
    work directory still says why the baseline is red."""
    lines = log.read_text(errors="replace").splitlines()
    failing = [ln for ln in lines if _STDOUT_FAIL.search(ln) or "recorded an issue" in ln]
    print("mutate: baseline failures:", *(failing[:40] or lines[-40:]), sep="\n  ", file=sys.stderr)


def _stdout_test_count(log: Path) -> int:
    text = log.read_text(errors="replace")
    counts = [int(n) for n in re.findall(r"Test run with (\d+) tests?\b", text)]
    counts += [int(n) for n in re.findall(r"Executed (\d+) tests?\b", text)]
    return max(counts, default=0)


def run(args) -> int:
    module, mutants = select(args)
    priority = {op: i for i, op in enumerate(OPERATORS)}
    mutants.sort(key=lambda m: (priority[m.operator], m.file, m.line, m.column))
    swift = args.swift
    work = Path(tempfile.mkdtemp(prefix=f"rv-mutate-{args.module}-"))
    out_path = Path(args.out) if args.out else ROOT / ".build" / "mutation" / f"{args.module}.json"
    out_path.parent.mkdir(parents=True, exist_ok=True)
    signal.signal(signal.SIGTERM, _on_signal)

    dirty = subprocess.run(["git", "status", "--porcelain", "--", module["sources"]],
                           cwd=ROOT, capture_output=True, text=True).stdout.strip()
    if dirty:
        print(f"mutate: {module['sources']} has uncommitted changes; commit or stash first", file=sys.stderr)
        return 2

    commit = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
    report = {
        "schema": 1,
        "module": args.module,
        "commit": commit,
        "testFilter": module["filter"],
        "startedAt": datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds"),
        "selection": {k: getattr(args, k) for k in ("files", "operators", "changed_since", "shard", "max_mutants", "seed")},
    }

    print(f"mutate: {len(mutants)} mutants in {args.module}; baseline build and tests first", flush=True)
    code, build_s = _run([swift, "build", "--build-tests"], args.build_timeout, work / "baseline-build.log")
    if code != 0:
        print(f"mutate: baseline build failed; see {work/'baseline-build.log'}", file=sys.stderr)
        return 2
    xunit = work / "baseline.xml"
    code, test_s = _run(_test_cmd(swift, module, xunit), args.build_timeout, work / "baseline-test.log")
    if code != 0:
        print(f"mutate: baseline tests are red; nothing can be measured. See {work/'baseline-test.log'}", file=sys.stderr)
        _print_failures(work / "baseline-test.log")
        return 2
    baseline = _xunit_results(xunit)
    universe = baseline[0] if baseline else set()
    if not universe and not _stdout_test_count(work / "baseline-test.log"):
        # A filter that matched nothing passes trivially and would report
        # every mutant as a survivor; that is a broken run, not a result.
        print("mutate: the test filter ran no tests; nothing can be measured", file=sys.stderr)
        return 2
    test_timeout = max(120.0, test_s * args.timeout_factor)
    report["baseline"] = {"buildSeconds": round(build_s, 1), "testSeconds": round(test_s, 1),
                          "tests": len(universe), "testTimeoutSeconds": round(test_timeout)}
    print(f"mutate: baseline green: {len(universe)} tests in {test_s:.0f}s; per-mutant test timeout {test_timeout:.0f}s", flush=True)

    deadline = time.monotonic() + args.budget_minutes * 60 if args.budget_minutes else None
    if args.stop_at:
        # Wall-clock cap: the next mutant must be expected to finish by then.
        cap = time.monotonic() + (args.stop_at - time.time())
        deadline = min(deadline, cap) if deadline else cap
    known = known_survivor_keys(args.known_survivors or [])
    estimate = test_s + 60.0  # one incremental build plus the filtered tests
    killers: set[str] = set()
    originals: dict[str, str] = {}
    try:
        for i, mu in enumerate(mutants, 1):
            if deadline and time.monotonic() + (estimate if args.stop_at else 0) > deadline:
                mu.status = "not-run"
                continue
            path = ROOT / mu.file
            original = originals.setdefault(mu.file, path.read_text(encoding="utf-8"))
            assert original[mu.start:mu.end] == mu.original, mu.id
            started = time.monotonic()
            path.write_text(original[:mu.start] + mu.mutated + original[mu.end:], encoding="utf-8")
            try:
                blog = work / f"{mu.id}-build.log"
                code, _ = _run([swift, "build", "--build-tests"], args.build_timeout, blog)
                if code != 0:
                    mu.status = "unviable" if code is not None else "build-timeout"
                else:
                    mx = work / f"{mu.id}.xml"
                    tlog = work / f"{mu.id}-test.log"
                    code, _ = _run(_test_cmd(swift, module, mx), test_timeout, tlog)
                    if code is None:
                        mu.status = "killed"
                        mu.killedBy = ["<timeout>"]
                    elif code != 0:
                        mu.status = "killed"
                        res = _xunit_results(mx)
                        failed = res[1] if res else _stdout_failures(tlog)
                        mu.killedBy = sorted(failed) or ["<nonzero exit>"]
                        killers.update(failed)
                    else:
                        mu.status = "survived"
                    for f in list(work.glob(f"{mu.id}*")):
                        if mu.status != "survived" or f.suffix == ".xml":
                            f.unlink()
            finally:
                path.write_text(original, encoding="utf-8")
            mu.seconds = round(time.monotonic() - started, 1)
            estimate = max(estimate, mu.seconds)
            mu.known = mu.status == "survived" and mu.key() in known
            mark = {"killed": "✓", "survived": "✗ SURVIVED (known)" if mu.known else "✗ SURVIVED"}.get(mu.status, mu.status)
            print(f"[{i}/{len(mutants)}] {mark}  {mu.file}:{mu.line}:{mu.column} {mu.operator}  "
                  f"{mu.original!r} -> {mu.mutated!r}", flush=True)
    except (Interrupted, KeyboardInterrupt):
        for m in mutants:
            if m.status == "pending":
                m.status = "not-run"
    finally:
        for rel, text in originals.items():
            (ROOT / rel).write_text(text, encoding="utf-8")

    counts: dict[str, int] = {}
    for m in mutants:
        counts[m.status] = counts.get(m.status, 0) + 1
    judged = counts.get("killed", 0) + counts.get("survived", 0)
    report["totals"] = {"mutants": len(mutants), **counts}
    report["score"] = round(counts.get("killed", 0) / judged, 4) if judged else None
    report["survivors"] = [m.public() for m in mutants if m.status == "survived"]
    report["newSurvivors"] = [m.public() for m in mutants if m.status == "survived" and not m.known]
    complete = (counts.get("not-run", 0) == 0 and not args.shard and args.max_mutants is None
                and not args.changed_since and not args.files and not args.operators)
    # A shard covers its slice completely when nothing in it was sampled
    # out or left unrun; `merge` needs every shard complete to name tests
    # that never killed anything.
    report["sliceComplete"] = (counts.get("not-run", 0) == 0 and args.max_mutants is None
                               and not args.changed_since and not args.files and not args.operators)
    report["complete"] = complete
    report["tests"] = sorted(universe)
    report["killers"] = sorted(killers)
    report["testsThatNeverKilled"] = sorted(universe - killers) if complete and universe else None
    report["mutants"] = [m.public() for m in mutants]
    report["logs"] = str(work)
    out_path.write_text(json.dumps(report, indent=2) + "\n")

    survivors = report["survivors"]
    print(f"\nmutate: {judged} judged, {counts.get('killed', 0)} killed, {len(survivors)} survived, "
          f"{counts.get('unviable', 0)} unviable; score {report['score']}; report {out_path}")
    for s in survivors:
        print(f"  SURVIVED {s['file']}:{s['line']}:{s['column']} {s['operator']}: {s['original']!r} -> {s['mutated']!r}")
    fresh = report["newSurvivors"]
    if args.annotate:
        for s in fresh:
            change = f"{s['original']} -> {s['mutated']}".replace("\n", " ")[:160]
            print(f"::error file={s['file']},line={s['line']},col={s['column']},title=mutant survived ({s['operator']})::"
                  f"No {' or '.join(report['testFilter'])} test fails when this changes: {change}. "
                  "Add a test or corpus row that kills it (docs/mutation-testing.md).")
        if counts.get("not-run"):
            print(f"::warning title=mutation time cap::{counts['not-run']} mutant(s) on changed lines were not run "
                  "before the time cap; nightly and `Scripts/mutate.py run --changed-since` cover them.")
    if args.summary:
        write_summary(Path(args.summary), report)
    return 1 if fresh and args.fail_on_survivor else 0


def known_survivor_keys(paths: list[str]) -> set[tuple]:
    """Survivors already reported by earlier runs (e.g. the nightly merged
    report), keyed without the line so unrelated edits above don't move them."""
    keys = set()
    for p in paths:
        try:
            report = json.loads(Path(p).read_text())
        except (OSError, ValueError) as err:
            print(f"mutate: ignoring known-survivors report {p}: {err}", file=sys.stderr)
            continue
        for s in report.get("survivors") or []:
            keys.add((s.get("file"), s.get("operator"), s.get("original"), s.get("mutated")))
    return keys


def write_summary(path: Path, report: dict) -> None:
    t = report["totals"]
    lines = [
        f"## Mutation testing: {report['module']}",
        "",
        f"Score **{report['score']}** ({t.get('killed', 0)} killed, {t.get('survived', 0)} survived, "
        f"{t.get('unviable', 0)} unviable, {t.get('not-run', 0)} not run) at `{report['commit'][:12]}`.",
        "",
    ]
    if report["survivors"]:
        lines += ["| Survivor | Operator | Change |", "|---|---|---|"]
        for s in report["survivors"][:200]:
            change = f"`{s['original'][:60]}` → `{s['mutated'][:60]}`".replace("|", "\\|").replace("\n", " ")
            lines.append(f"| `{s['file']}:{s['line']}` | {s['operator']} | {change} |")
        lines.append("")
    with path.open("a") as fh:
        fh.write("\n".join(lines) + "\n")


def merge_cmd(args) -> int:
    """Combine shard reports (same module, same commit) into one."""
    reports = [json.loads(Path(f).read_text()) for f in args.reports]
    if not reports:
        sys.exit("mutate: merge needs at least one report")
    first = reports[0]
    for r in reports[1:]:
        if (r["module"], r["commit"]) != (first["module"], first["commit"]):
            sys.exit("mutate: merge reports must share module and commit")
    mutants = [m for r in reports for m in r["mutants"]]
    counts: dict[str, int] = {}
    for m in mutants:
        counts[m["status"]] = counts.get(m["status"], 0) + 1
    judged = counts.get("killed", 0) + counts.get("survived", 0)
    shards = {(r.get("selection") or {}).get("shard") for r in reports}
    n = None
    if all(shards) and len(shards) == len(reports):
        totals = {s.split("/")[1] for s in shards}
        n = int(totals.pop()) if len(totals) == 1 else None
    complete = (n == len(reports) and all(r.get("sliceComplete") for r in reports)) or \
        (len(reports) == 1 and first.get("complete"))
    universe = set().union(*(set(r.get("tests") or []) for r in reports))
    killers = set().union(*(set(r.get("killers") or []) for r in reports))
    merged = {
        "schema": 1, "module": first["module"], "commit": first["commit"],
        "testFilter": first["testFilter"], "startedAt": min(r["startedAt"] for r in reports),
        "shards": len(reports), "baseline": first.get("baseline"),
        "totals": {"mutants": len(mutants), **counts},
        "score": round(counts.get("killed", 0) / judged, 4) if judged else None,
        "survivors": [m for m in mutants if m["status"] == "survived"],
        "complete": complete, "tests": sorted(universe), "killers": sorted(killers),
        "testsThatNeverKilled": sorted(universe - killers) if complete and universe else None,
        "mutants": mutants,
    }
    Path(args.out).write_text(json.dumps(merged, indent=2) + "\n")
    if args.summary:
        write_summary(Path(args.summary), merged)
    print(f"mutate: merged {len(reports)} reports: {judged} judged, {len(merged['survivors'])} survived, "
          f"score {merged['score']}; {args.out}")
    return 0


def list_cmd(args) -> int:
    _, mutants = select(args)
    if args.json:
        print(json.dumps([m.public() for m in mutants], indent=2))
        return 0
    by_op: dict[str, int] = {}
    for m in mutants:
        by_op[m.operator] = by_op.get(m.operator, 0) + 1
        orig = m.original if len(m.original) < 70 else m.original[:67] + "..."
        print(f"{m.id}  {m.file}:{m.line}:{m.column}  {m.operator}  {orig!r} -> {m.mutated!r}")
    print(f"\n{len(mutants)} mutants: " + ", ".join(f"{k} {v}" for k, v in sorted(by_op.items())), file=sys.stderr)
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    mp = sub.add_parser("merge", help="combine shard reports into one")
    mp.add_argument("reports", nargs="+")
    mp.add_argument("--out", required=True)
    mp.add_argument("--summary")
    for name in ("list", "run"):
        p = sub.add_parser(name)
        p.add_argument("--module", default="RVEngine", choices=sorted(MODULES))
        p.add_argument("--files", action="append")
        p.add_argument("--operators")
        p.add_argument("--changed-since")
        p.add_argument("--shard")
        p.add_argument("--max-mutants", type=int)
        p.add_argument("--seed", type=int, default=0)
        if name == "list":
            p.add_argument("--json", action="store_true")
        else:
            p.add_argument("--out")
            p.add_argument("--summary")
            p.add_argument("--swift", default="swift")
            p.add_argument("--budget-minutes", type=float)
            p.add_argument("--build-timeout", type=float, default=1800)
            p.add_argument("--timeout-factor", type=float, default=3.0)
            p.add_argument("--fail-on-survivor", action="store_true")
            p.add_argument("--stop-at", type=float)
            p.add_argument("--known-survivors", action="append")
            p.add_argument("--annotate", action="store_true")
    args = ap.parse_args(argv)
    return {"list": list_cmd, "run": run, "merge": merge_cmd}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
