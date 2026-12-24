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
  Scripts/mutate.py gate   shard*.json --planned N --out check.json
                                                       one verdict for a PR

Selection options (list and run):
  --module M         RVEngine (default), RVPacks or RVPolicy; see MODULES
  --files GLOB       only source files matching GLOB (repeatable)
  --operators A,B    only these operators (default: all; see OPERATORS)
  --changed-since R  only mutants on lines changed since git ref R
  --shard K/N        the K-th of N slices (1-based), for CI matrices; a mutant
                     keeps its slice as the code around it changes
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
  --known-survivors R  an earlier report from main, newest first (repeatable):
                     the first one that judged a mutant's text says whether
                     main already had that gap. See "Whose survivor" below
  --fail-on-survivor exit 1 when a new survivor is found, 3 when none is but
                     some mutants were not judged (default: report only)
  --annotate         print a GitHub annotation at each new survivor, and for
                     the mutants nothing judged

Whose survivor (its `origin` in the report):
  new      with --changed-since: the change adds this text (more copies of it
           than the base has, counted over the module's changed files, so a
           moved guard is not new), or every copy on main was killed.
           Without it: no known report lists it
  known    a known report lists it as a survivor; each listed survivor
           excuses one mutant, not every copy of the same text
  unknown  the text was already on the base, and no report judged it

The JSON report (schema 1) lists every mutant with file, line, column,
operator, the original and mutated text, its status and the tests that
killed it; "survivors" repeats the survived ones; "testsThatNeverKilled"
lists tests that ran against every mutant and failed none (only when the
run covered every selected mutant, since a sample cannot show that).

Exit status: 0 done (survivors are reported, not failed, unless
--fail-on-survivor); 1 new survivors with --fail-on-survivor; 2 the unmutated
baseline failed to build or pass, so nothing was measured; 3 no new survivor,
but some mutants were never judged (time cap, or they did not compile), with
--fail-on-survivor.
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
from collections import Counter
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
    origin: str = ""     # of a survivor: new, known or unknown
    skip: str = ""       # the reason on its line's `// mutate:skip: reason`

    def key(self) -> tuple:
        return (self.file, self.operator, self.original, self.mutated)

    def text(self) -> tuple:
        """The key without the file, so code moved between files matches."""
        return self.key()[1:]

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

# A mutant that turns a stop into an allow is never equivalent to the original,
# so `mutate:skip` does not apply to it.
NEVER_SKIPPED = {"deny-to-allow", "indeterminate-to-allow"}
# The rest of a line after its last `}`: nothing, or a comment.
_EOL = r"[ \t]*(?://[^\n]*)?$"
_SKIP = re.compile(r"//.*\bmutate:skip:[ \t]*(\w.*\S)")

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

    for m in re.finditer(r"^[ \t]*(?:\}[ \t]*else[ \t]+)?if[ \t]+(.+?)[ \t]*\{[ \t]*return\b[^\n]*\}" + _EOL,
                         text, re.M):
        cond_s, cond_e = m.span(1)
        # A bound name (`if let x = y { return x }`) is used in the body, so
        # replacing the condition cannot compile; skip it rather than spend a build.
        if _balanced(m.group(1)) and not re.search(r"\b(let|var|case)\b", m.group(1)):
            add("drop-early-return", cond_s, cond_e, "false", anchor=_kw(text, m))
    for m in re.finditer(r"^[ \t]*guard[ \t]+(.+?)[ \t]+else[ \t]*\{[ \t]*return\b[^\n]*\}" + _EOL,
                         text, re.M):
        cond_s, cond_e = m.span(1)
        cond = m.group(1)
        if _balanced(cond) and not _UNWRAPPABLE.search(cond):
            add("drop-early-return", cond_s, cond_e, "true", anchor=_kw(text, m))

    for m in re.finditer(r"^[ \t]*(?:\}[ \t]*else[ \t]+)?if[ \t]+(.+?)[ \t]*\{[ \t]*(?:$|[^\n]*\}" + _EOL + ")",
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

    # Lines that opt out say why:  // mutate:skip: <reason>. No reason, no skip.
    reasons = {i + 1: m.group(1) for i, ln in enumerate(text.splitlines()) if (m := _SKIP.search(ln))}
    for mu in out:
        if mu.operator not in NEVER_SKIPPED:
            mu.skip = reasons.get(mu.line, "")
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


def added_copies(ref: str, source_dir: str) -> Counter:
    """How many more mutants with each key the change has than its base
    (negative: fewer). Files the change leaves alone cancel out."""
    def git(*cmd: str) -> str:
        return subprocess.run(["git", *cmd], cwd=ROOT, capture_output=True, text=True, check=True).stdout

    base = git("merge-base", ref, "HEAD").strip()
    net: Counter = Counter()
    for entry in git("diff", "--name-status", "--no-renames", base, "HEAD", "--", source_dir).splitlines():
        status, path = entry.split("\t", 1)
        if not path.endswith(".swift"):
            continue
        if status != "D":
            net.update(m.key() for m in find_mutants(path, git("show", f"HEAD:{path}")) if not m.skip)
        if status != "A":
            net.subtract(m.key() for m in find_mutants(path, git("show", f"{base}:{path}")))
    return net


def by_text(net: Counter) -> Counter:
    out: Counter = Counter()
    for key, n in net.items():
        out[key[1:]] += n
    return out


def content_slice(m: Mutant, n: int) -> int:
    # Without the file: `on_main` matches a moved guard by its text alone.
    key = "\0".join((m.operator, m.original, m.mutated))
    return int(hashlib.sha1(key.encode()).hexdigest(), 16) % n


def select(args) -> tuple[dict, list[Mutant], list[Mutant]]:
    """(module, mutants to judge, mutants skipped with a reason)."""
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
    skipped = [m for m in mutants if m.skip]
    mutants = [m for m in mutants if not m.skip]
    if args.shard:
        k, n = (int(x) for x in args.shard.split("/"))
        if not 1 <= k <= n:
            sys.exit("mutate: --shard K/N needs 1 <= K <= N")
        if args.changed_since:
            mutants = [m for i, m in enumerate(mutants) if i % n == k - 1]
        else:
            # By content, so that a mutant keeps its slice when others are
            # added above it, and equal mutants of a file are judged together.
            mutants = [m for m in mutants if content_slice(m, n) == k - 1]
    if args.max_mutants is not None and len(mutants) > args.max_mutants:
        rng = random.Random(args.seed)
        keep = set(id(m) for m in rng.sample(mutants, args.max_mutants))
        mutants = [m for m in mutants if id(m) in keep]
    return module, mutants, skipped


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
    module, mutants, skipped = select(args)
    net = added_copies(args.changed_since, module["sources"]) if args.changed_since else None
    added = by_text(net) if net is not None else Counter()
    priority = {op: i for i, op in enumerate(OPERATORS)}
    # Code the change adds comes before code it only moved or reformatted.
    mutants.sort(key=lambda m: (added[m.text()] <= 0, priority[m.operator], m.file, m.line, m.column))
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
            mark = {"killed": "✓", "survived": "✗ SURVIVED"}.get(mu.status, mu.status)
            print(f"[{i}/{len(mutants)}] {mark}  {mu.file}:{mu.line}:{mu.column} {mu.operator}  "
                  f"{mu.original!r} -> {mu.mutated!r}", flush=True)
    except (Interrupted, KeyboardInterrupt):
        for m in mutants:
            if m.status == "pending":
                m.status = "not-run"
    finally:
        for rel, text in originals.items():
            (ROOT / rel).write_text(text, encoding="utf-8")

    attribute([m for m in mutants if m.status == "survived"], net, main_records(args.known_survivors or []))
    counts: dict[str, int] = {}
    for m in mutants:
        counts[m.status] = counts.get(m.status, 0) + 1
    judged = counts.get("killed", 0) + counts.get("survived", 0)
    unjudged = [m for m in mutants if m.status not in ("killed", "survived")]
    report["totals"] = {"mutants": len(mutants), **counts}
    report["score"] = round(counts.get("killed", 0) / judged, 4) if judged else None
    report["survivors"] = [m.public() for m in mutants if m.status == "survived"]
    report["newSurvivors"] = [m.public() for m in mutants if m.origin == "new"]
    report["skipped"] = [m.public() for m in skipped]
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
    print(f"\nmutate: {judged} of {len(mutants)} judged, {counts.get('killed', 0)} killed, {len(survivors)} survived, "
          f"{counts.get('unviable', 0)} unviable; score {report['score']}; report {out_path}")
    for s in survivors:
        print(f"  SURVIVED ({s['origin']}) {s['file']}:{s['line']}:{s['column']} {s['operator']}: {s['original']!r} -> {s['mutated']!r}")
    for m in skipped:
        print(f"  skipped {m.file}:{m.line} {m.operator}: {m.skip}")
    fresh = report["newSurvivors"]
    if args.annotate:
        annotate(report, unjudged)
    if args.summary:
        write_summary(Path(args.summary), report)
    if not args.fail_on_survivor:
        return 0
    return 1 if fresh else 3 if unjudged else 0


def annotate(report: dict, unjudged: list[Mutant]) -> None:
    for s in report["newSurvivors"]:
        change = f"{s['original']} -> {s['mutated']}".replace("\n", " ")[:160]
        print(f"::error file={s['file']},line={s['line']},col={s['column']},title=mutant survived ({s['operator']})::"
              f"No {' or '.join(report['testFilter'])} test fails when this changes: {change}. "
              "Add a test or corpus row that kills it (docs/mutation-testing.md).")
    for s in report["survivors"]:
        if s["origin"] == "unknown":
            print(f"::warning file={s['file']},line={s['line']},title=mutant survived, already on main ({s['operator']})::"
                  "This text was on main before this change and no nightly run has judged it, so it does not fail the check.")
    for status in sorted({m.status for m in unjudged}):
        them = [m for m in unjudged if m.status == status]
        where = ", ".join(f"{m.file}:{m.line}" for m in them[:10]) + (", ..." if len(them) > 10 else "")
        why = {"not-run": "not run before the time cap", "unviable": "did not compile"}.get(status, status)
        print(f"::warning title={len(them)} mutant(s) not judged ({status})::{why}: {where}. No test result covers them; "
              "`Scripts/mutate.py run --changed-since origin/main` judges them locally.")


def main_records(paths: list[str]) -> list[dict[tuple, Counter]]:
    """Per report, in the order given: mutant key (with and without its file)
    to how many copies survived, were killed, or were not judged. A kill by
    timeout alone may be a loaded runner, so it is not counted as judged."""
    records = []
    for p in paths:
        try:
            mutants = json.loads(Path(p).read_text())["mutants"]
            record: dict[tuple, Counter] = {}
            for m in mutants:
                status = m["status"]
                if status not in ("survived", "killed") or m.get("killedBy") == ["<timeout>"]:
                    status = "unjudged"
                text = (m["operator"], m["original"], m["mutated"])
                for key in ((m["file"], *text), text):
                    record.setdefault(key, Counter())[status] += 1
        except (OSError, ValueError, KeyError, TypeError) as err:
            print(f"mutate: ignoring known-survivors report {p}: {err!r}", file=sys.stderr)
            continue
        records.append(record)
    return records


def on_main(records: list[dict[tuple, Counter]], mu: Mutant) -> tuple[tuple, Counter]:
    """What the first report that judged this mutant's text says of it. The
    same file comes first; a file no report has seen is matched by text."""
    for key in (mu.key(), mu.text()):
        seen = [r[key] for r in records if key in r]
        for counts in seen:
            if counts["survived"] or counts["killed"]:
                return key, counts
        if seen:
            return key, seen[0]
    return mu.key(), Counter()


def attribute(survivors: list[Mutant], net: Counter | None, records: list[dict[tuple, Counter]]) -> None:
    """Sets each survivor's origin; the module docstring says what each means."""
    added = by_text(net) if net is not None else Counter()
    excused: Counter = Counter()
    # Copies in a file that gained some, then later lines, are taken as the
    # added ones: which of two identical guards is new cannot be told apart.
    for mu in sorted(survivors, key=lambda m: (-(net or Counter())[m.key()], m.file, -m.line, -m.column)):
        if added[mu.text()] > 0:
            added[mu.text()] -= 1
            mu.origin = "new"
            continue
        key, main = on_main(records, mu)
        if excused[key] < main["survived"]:
            excused[key] += 1
            mu.origin = "known"
        elif net is None or (main["killed"] and not main["unjudged"]):
            mu.origin = "new"
        else:
            mu.origin = "unknown"


def gate_cmd(args) -> int:
    """One verdict over a PR's shard reports, as a check-run body. Success
    needs every planned mutant judged; what nothing judged, or a survivor of
    unknown origin, is neutral, never success."""
    mutants, skipped = [], []
    for f in args.reports:
        report = json.loads(Path(f).read_text())
        mutants += report["mutants"]
        skipped += [m for m in report.get("skipped") or [] if m not in skipped]
    survivors = [m for m in mutants if m["status"] == "survived"]
    judged = len(survivors) + sum(m["status"] == "killed" for m in mutants)
    new, unknown = ([m for m in survivors if m["origin"] == o] for o in ("new", "unknown"))
    unviable = sum(m["status"] == "unviable" for m in mutants)
    if new:
        conclusion = "failure"
    elif judged < args.planned or unknown:
        conclusion = "neutral"
    else:
        conclusion = "success"
    title = f"{judged} of {args.planned} mutants judged"
    if args.planned == 0:
        title = "no fail-closed mutant to judge on the changed lines"
    if new:
        title += f", {len(new)} new survivor(s)"
    if unknown:
        title += f", {len(unknown)} survivor(s) already on main"
    if unviable:
        title += f", {unviable} did not compile"
    if skipped:
        title += f", {len(skipped)} skipped by comment"

    lines = [title + ".", ""]
    if judged < args.planned:
        lines += [f"{args.planned - judged} mutant(s) on the changed lines have no result, so this check does not "
                  "pass or fail them. To judge them: `Scripts/mutate.py run --changed-since origin/main "
                  "--operators deny-to-allow,indeterminate-to-allow,drop-early-return,negate-guard`.", ""]
    for heading, rows in (("New survivors", new), ("Survivors already on main, never judged there", unknown),
                          ("Known survivors", [m for m in survivors if m["origin"] == "known"]),
                          ("Not judged", [m for m in mutants if m["status"] not in ("killed", "survived")]),
                          ("Skipped by `mutate:skip`", skipped)):
        if rows:
            lines += [f"### {heading}", ""]
            lines += [f"- `{m['file']}:{m['line']}` {m['operator']}" + (f": {m['skip']}" if m.get("skip") else "")
                      + (f" ({m['status']})" if heading == "Not judged" else "") for m in rows[:100]]
            lines.append("")
    body = {"name": "mutation verdict", "status": "completed", "conclusion": conclusion,
            "output": {"title": title, "summary": "\n".join(lines)[:60000]}}
    if args.head_sha:
        body["head_sha"] = args.head_sha
    Path(args.out).write_text(json.dumps(body, indent=2) + "\n")
    if args.summary:
        with open(args.summary, "a") as fh:
            fh.write(f"## Mutation verdict: {conclusion}\n\n" + "\n".join(lines) + "\n")
    print(f"mutate: {conclusion}: {title}")
    return 1 if conclusion == "failure" else 0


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
    _, mutants, skipped = select(args)
    if args.json:
        print(json.dumps([m.public() for m in mutants + skipped], indent=2))
        return 0
    by_op: dict[str, int] = {}
    for m in mutants:
        by_op[m.operator] = by_op.get(m.operator, 0) + 1
        orig = m.original if len(m.original) < 70 else m.original[:67] + "..."
        print(f"{m.id}  {m.file}:{m.line}:{m.column}  {m.operator}  {orig!r} -> {m.mutated!r}")
    if skipped:
        print(f"{len(skipped)} skipped by `mutate:skip`", file=sys.stderr)
    print(f"\n{len(mutants)} mutants: " + ", ".join(f"{k} {v}" for k, v in sorted(by_op.items())), file=sys.stderr)
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    mp = sub.add_parser("merge", help="combine shard reports into one")
    mp.add_argument("reports", nargs="+")
    mp.add_argument("--out", required=True)
    mp.add_argument("--summary")
    gp = sub.add_parser("gate", help="one check verdict from a PR's shard reports")
    gp.add_argument("reports", nargs="*")
    gp.add_argument("--planned", type=int, required=True)
    gp.add_argument("--out", required=True)
    gp.add_argument("--head-sha")
    gp.add_argument("--summary")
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
    return {"list": list_cmd, "run": run, "merge": merge_cmd, "gate": gate_cmd}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
