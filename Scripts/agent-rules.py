#!/usr/bin/env python3
"""Rules that used to live as prose in .claude/skills, now checked.

Each check prints violations and exits 1 on failure. Run one check:

    python3 Scripts/agent-rules.py <check>     # see --list

Scripts/preflight.sh runs every check here. Ratchet baselines live in
Scripts/agent-rules/*.baseline: a listed file may shrink, never grow, and an
unlisted file must meet the rule outright. After making a file comply, run
`python3 Scripts/agent-rules.py <check> --rebaseline` to tighten the baseline.
"""
from __future__ import annotations

import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources"
BASELINES = ROOT / "Scripts" / "agent-rules"
CORPUS = ROOT / "Tests" / "RVEngineTests" / "Fixtures" / "corpus"


def swift_files(*dirs: Path):
    for d in dirs:
        if d.is_dir():
            yield from sorted(d.rglob("*.swift"))


def rel(p: Path) -> str:
    return p.relative_to(ROOT).as_posix()


def read_baseline(name: str) -> dict[str, int]:
    path = BASELINES / f"{name}.baseline"
    out: dict[str, int] = {}
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            key, _, count = line.rpartition(" ")
            out[key] = int(count)
    return out


def write_baseline(name: str, header: str, counts: dict[str, int]) -> None:
    BASELINES.mkdir(parents=True, exist_ok=True)
    lines = [f"# {header}", "# path count  (may shrink, never grow; regenerate with --rebaseline)"]
    lines += [f"{k} {v}" for k, v in sorted(counts.items())]
    (BASELINES / f"{name}.baseline").write_text("\n".join(lines) + "\n")


def ratchet(name: str, header: str, counts: dict[str, int], limit_unlisted: int, rebaseline: bool,
            admit_new: bool = True) -> list[str]:
    """counts: per-file measure. Unlisted files must be <= limit_unlisted.
    admit_new=False: a rebaseline never adds a file the baseline did not list."""
    if rebaseline:
        old = read_baseline(name)
        # Never loosen: a listed file keeps the smaller of its old and new count.
        new = {k: min(v, old.get(k, v)) for k, v in counts.items()
               if v > limit_unlisted and (admit_new or k in old or not old)}
        write_baseline(name, header, new)
        return []
    base = read_baseline(name)
    errors = []
    for path, n in sorted(counts.items()):
        allowed = base.get(path, limit_unlisted)
        if n > allowed:
            errors.append(f"{path}: {n} (allowed {allowed})")
    return errors


# ─── file-lines: thermo-nuclear rule "no Swift file over 800 lines" ─────────

FILE_LINES_CAP = 800
# The cap was 1000 until this rule tightened. A listed file that was under it
# may still move by this many lines, but never past the old cap, so a small edit
# written before the row existed does not fail once both are merged.
FILE_LINES_OLD_CAP = 1000
FILE_LINES_SLACK = 50


def check_file_lines(rebaseline: bool) -> list[str]:
    counts = {rel(p): sum(1 for _ in p.open(encoding="utf-8", errors="replace")) for p in swift_files(SOURCES)}
    header = f"Sources/**/*.swift over {FILE_LINES_CAP} lines"
    if rebaseline:
        return ratchet("file-lines", header, counts, FILE_LINES_CAP, True, admit_new=False)
    base = read_baseline("file-lines")
    lower = "python3 Scripts/agent-rules.py file-lines --rebaseline"
    errs = []
    for path, n in sorted(counts.items()):
        row = base.get(path)
        # The row stays put when a file uses its slack (a rebaseline only
        # lowers it), so the slack cannot add up.
        allowed = FILE_LINES_CAP if row is None else max(row, min(row + FILE_LINES_SLACK, FILE_LINES_OLD_CAP))
        if n > allowed:
            errs.append(f"{path}: {n} (allowed {allowed}) — split the file by responsibility; do not grow a listed file")
    # Ratchet down: a listed file that shrank by more than the slack, fell
    # under the cap, or is gone must lower or leave its row, so the headroom
    # can't be spent again later.
    for path, row in sorted(base.items()):
        n = counts.get(path)
        if n is None:
            errs.append(f"{path}: listed in file-lines.baseline but no longer exists — run: {lower}")
        elif n <= FILE_LINES_CAP or n < row - FILE_LINES_SLACK:
            errs.append(f"{path}: {n} lines, baseline says {row} — lower it: {lower}")
    return errs


# ─── unsafe-concurrency: every escape hatch states its invariant ────────────

UNSAFE = re.compile(r"@unchecked\s+Sendable|nonisolated\(unsafe\)|@preconcurrency")


def check_unsafe_concurrency(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(SOURCES):
        lines = p.read_text(encoding="utf-8", errors="replace").splitlines()
        n = 0
        for i, line in enumerate(lines):
            code = line.split("//", 1)[0]
            if not UNSAFE.search(code):
                continue
            prev = lines[i - 1].strip() if i else ""
            if "//" in line or prev.startswith("//") or prev.startswith("///") or prev.startswith("*"):
                continue
            n += 1
        if n:
            counts[rel(p)] = n
    errs = ratchet("unsafe-concurrency", "@unchecked Sendable / nonisolated(unsafe) / @preconcurrency without an invariant comment", counts, 0, rebaseline)
    return [e + " — add a // comment on the line or the line above saying why it is safe" for e in errs]


# ─── test-style: no force unwrap inside #expect / #require ──────────────────
# A `!` inside an expectation crashes the whole test process instead of
# failing one test. Use `try #require(x)` and compare the result.

TESTS = ROOT / "Tests"
EXPECT_BANG = re.compile(r"#(?:expect|require)\(.*[\w\)\]]!(?!=)")


def check_test_force_unwrap(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(TESTS):
        n = sum(1 for line in p.read_text(encoding="utf-8", errors="replace").splitlines()
                if EXPECT_BANG.search(line.split("//", 1)[0]))
        if n:
            counts[rel(p)] = n
    errs = ratchet("test-force-unwrap", "force unwrap (x!) inside #expect / #require", counts, 0, rebaseline)
    return [e + " — bind with `let x = try #require(...)` instead of `!` inside an expectation" for e in errs]


# ─── disabled-tests: switched-off tests are visible and can't quietly grow ──

DISABLED = re.compile(r"\.disabled\(|withKnownIssue\(")


def check_disabled_tests(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(TESTS):
        n = sum(1 for line in p.read_text(encoding="utf-8", errors="replace").splitlines()
                if DISABLED.search(line.split("//", 1)[0]))
        if n:
            counts[rel(p)] = n
    errs = ratchet("disabled-tests", ".disabled(...) / withKnownIssue(...) per test file", counts, 0, rebaseline)
    return [e + " — fix the test, or rebaseline in the same PR and say why in its description" for e in errs]


# ─── silent-skips: a test that cannot run here says so ──────────────────────
# A bare `return` on an environment check reports "passed" for a test that
# checked nothing. Use a trait when the condition is known before the test
# starts (`@Test(.enabled(if: getuid() != 0, "why"))`) and
# `try Test.cancel("why")` when it is found mid-test. A printed "skipped"
# marker is the same silence, in a log nobody reads.

ENV_PROBE = re.compile(r"\b(?:getuid|geteuid)\(\)|isExecutableFile|hostReaches|ContainedLaunch|\bunprivileged\b|#available")
BARE_RETURN = re.compile(r"^else\s*\{\s*return\s*\}")
ROOT_RETURN = re.compile(r"\bif\b.*\b(?:getuid|geteuid)\(\)\s*==\s*0\b.*\{\s*return\s*\}")
SKIP_PRINT = re.compile(r"print\(.*(?:NOT-TESTED|skipped:)")


def check_silent_skips(_: bool) -> list[str]:
    errs: list[str] = []
    for p in swift_files(TESTS):
        lines = [l.split("//", 1)[0] for l in p.read_text(encoding="utf-8", errors="replace").splitlines()]
        for i, code in enumerate(lines):
            where = f"{rel(p)}:{i + 1}"
            if SKIP_PRINT.search(code):
                errs.append(f"{where}: printed skip marker")
            elif ROOT_RETURN.search(code):
                errs.append(f"{where}: bare return on the uid")
            elif re.search(r"\bguard\b", code):
                # The guard up to its else, which may sit a few lines down,
                # plus the line before it (`let x = probe; guard let x else`).
                window = " ".join(lines[i:i + 4])
                at = window.find(" else")
                if at < 0 or not ENV_PROBE.search(" ".join(lines[max(i - 1, 0):i]) + window[:at]):
                    continue
                if BARE_RETURN.match(window[at:].strip()):
                    errs.append(f"{where}: bare return on an environment check")
    return [e + " — use .enabled(if:, \"why\") or try Test.cancel(\"why\") so it reports skipped" for e in errs]


# ─── core-imports: hexagonal law for the functional core ────────────────────

CORE_IMPORTS = {
    # Synchronization is the standard library's Mutex/Atomic, for SharedState.swift.
    "RVDomain": {"Foundation", "Darwin", "Glibc", "Synchronization"},
    "RVEngine": {"Foundation", "Darwin", "Glibc", "RVDomain"},
    "RVHooks": {"Foundation", "RVDomain"},
}
# An import starts a statement: at a line's start, after `;`, or after the end
# of a block comment that began on an earlier line.
IMPORT = re.compile(r"(?:^|;|\*/)\s*(?:@[A-Za-z_]+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?`?([A-Za-z_][A-Za-z0-9_]*)", re.M)
_NOT_CODE = re.compile(r'"(?:\\.|[^"\\\n])*"|//.*|/\*.*?\*/')


def imports(path: Path) -> list[tuple[int, str]]:
    """(line, module) for every import in the file, several on a line included."""
    text = path.read_text(encoding="utf-8", errors="replace")
    # Strings and one-line comments go first, so nothing in them reads as `;` or `*/`.
    text = _NOT_CODE.sub(lambda m: '""' if m[0].startswith('"') else " ", text)
    return [(text.count("\n", 0, m.start(1)) + 1, m[1]) for m in IMPORT.finditer(text)]


def check_core_imports(_: bool) -> list[str]:
    errors = []
    for module, allowed in CORE_IMPORTS.items():
        for p in swift_files(SOURCES / module):
            for n, name in imports(p):
                if name not in allowed:
                    errors.append(f"{rel(p)}:{n}: {module} may import only {sorted(allowed)}, not {name}")
    return errors


# ─── module-layers: every module imports only modules below it ─────────────
#
# One layer number per directory under Sources/. A first-party `import X` in
# module M needs MODULE_LAYERS[X] < MODULE_LAYERS[M]: modules on the same layer
# may not import each other, and nothing imports upward. A new Sources/
# directory must be added here before it builds clean under preflight.
# Package.swift dependencies must follow the same order; SwiftPM checks the
# import is declared, this checks the direction.
#
# To add a module: give it the lowest layer above everything it imports.
# Moving a module down a layer is fine when its imports allow it; moving one
# up to admit a new import is an architecture change, so say why in the PR.

MODULE_LAYERS = {
    # 0 — leaves: no first-party imports.
    "RVDomain": 0, "RVFileStore": 0, "RVTheme": 0, "CRVPAM": 0, "CRVLinux": 0,
    # 1 — pure logic and wire formats over RVDomain.
    "RVEngine": 1, "RVPacks": 1, "RVHooks": 1, "RVIPC": 1, "RVLaya": 1,
    "RVHistory": 1, "RVUndo": 1, "RVAnalytics": 1, "RVPresentation": 1,
    # 2 — policy, scanning and presentation built on layer 1.
    "RVPolicy": 2, "RVScan": 2, "RVGlance": 2, "RVTUI": 2, "RVTerm": 2,
    "RVIsolationCore": 2,
    # 2.5 — what isolation is built from: the secret store and its gateway.
    "RVSecrets": 2.5,
    # 2.7 — the box's proxy; it asks through the gateway's approver.
    "RVEgress": 2.7,
    # 3 — isolation and the menu-bar views.
    "RVIsolation": 3, "RVGlanceUI": 3,
    # 4 — adapters over isolation.
    "RVMCP": 4, "RVXPC": 4, "RVJudgePool": 4, "RVWorkspaceTUI": 4,
    # 5 — the daemon service and the apps' UI cores.
    "RVService": 5, "RVMCPCustodianCore": 5, "RVOperatorUI": 5,
    # 6 — the CLI.
    "RVCLI": 6,
    # 2 — the box VM's holder. It imports only RVMicroVMCore, whose sources
    # are in Packages/rv-microvm: that package compiles both on macOS.
    "RVBoxHost": 2,
    # 3 — Firecracker behind that holder.
    "RVFirecracker": 3,
    # 9 — executables: may import any library; nothing imports them.
    "rv": 9, "rvd": 9, "rv-c": 9, "rv-guest-init": 9, "rv-guest-relay": 9,
    "rv-hook-local": 9,
    "rv-isolation-exec": 9, "rv-judge": 9, "rv-mcp-custodian": 9,
    "rv-mcp-custodian-linux": 9, "rv-mcp-probe": 9, "rv-mcp-signal-probe": 9,
    "rv-menu": 9, "rv-microvm": 9, "rv-operator-ui": 9, "rv-pty-claim": 9, "rv-run-probe": 9,
    "rv-terminal-probe": 9, "rv-workspace-host": 9,
}

# RVIsolation and the modules split out of it: they own processes, sockets
# and descriptors, and share one set of ratchets.
ISOLATION_MODULES = ["RVIsolationCore", "RVSecrets", "RVEgress", "RVIsolation"]

# Third-party and UI frameworks that only some modules may import, so a core
# module can't grow a UI, argument-parsing or terminal dependency by accident.
EXTERNAL_HOMES = {
    "ArgumentParser": {"RVCLI", "rv", "rv-microvm"},
    "SwiftUI": {"RVGlanceUI", "RVOperatorUI", "rv-menu", "rv-operator-ui"},
    "AppKit": {"RVGlanceUI", "RVOperatorUI", "RVCLI", "rv-menu", "rv-operator-ui"},
    # The umbrella that re-exports AppKit.
    "Cocoa": {"RVGlanceUI", "RVOperatorUI", "RVCLI", "rv-menu", "rv-operator-ui"},
    "SwiftTUICLI": {"RVWorkspaceTUI"},
    "SwiftTerm": {"RVWorkspaceTUI"},
}


def check_module_layers(_: bool) -> list[str]:
    errors = []
    modules = sorted(d.name for d in SOURCES.iterdir() if d.is_dir())
    # Swift spells a module with `-` in its target name as `_`.
    by_import = {m.replace("-", "_"): m for m in MODULE_LAYERS}
    for module in modules:
        if module not in MODULE_LAYERS:
            errors.append(f"Sources/{module}: not in MODULE_LAYERS — add it to Scripts/agent-rules.py with the lowest layer above everything it imports")
            continue
        layer = MODULE_LAYERS[module]
        for p in swift_files(SOURCES / module):
            for n, name in imports(p):
                if name in by_import:
                    target = by_import[name]
                    if target == module:
                        continue
                    if MODULE_LAYERS[target] >= layer:
                        errors.append(f"{rel(p)}:{n}: {module} (layer {layer}) imports {target} (layer {MODULE_LAYERS[target]}) — import only lower layers; move the shared type down (usually to RVDomain)")
                elif name in EXTERNAL_HOMES and module not in EXTERNAL_HOMES[name]:
                    errors.append(f"{rel(p)}:{n}: {module} imports {name}, which only {sorted(EXTERNAL_HOMES[name])} may import")
    for stale in sorted(set(MODULE_LAYERS) - set(modules)):
        errors.append(f"MODULE_LAYERS lists {stale}, which is not a directory under Sources/ — remove it")
    return errors


# ─── no-run-output: test, gate and proof output stays out of the repo ───────

RUN_OUTPUT_IN_DOCS = re.compile(r"\.(txt|json|jsonl|log)$")


def check_no_run_output(_: bool) -> list[str]:
    import subprocess
    tracked = subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True)
    if tracked.returncode != 0:
        # Fail closed: no file list must not read as "nothing committed".
        return [f"git ls-files failed: {tracked.stderr.strip()}"]
    errors = []
    for path in tracked.stdout.splitlines():
        if path.endswith(".log") or (path.startswith("docs/") and RUN_OUTPUT_IN_DOCS.search(path)):
            errors.append(f"{path}: run output is committed — attach it to the PR or CI run instead (docs/security/PHASE-LOGS.md)")
    return errors


# ─── core-purity: no clock, file system or environment in Domain/Packs ──────

IMPURE = re.compile(r"\bDate\(\)|\bDate\.now\b|\bDate\(timeIntervalSinceNow|\bFileManager\b|\bProcessInfo\b|\bgetenv\(")
# Injectable defaults are fine: the caller can pass its own clock.
INJECTED_DEFAULT = re.compile(r"=\s*Date\(\)|=\s*\{\s*Date\(\)\s*\}")


def check_core_purity(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(SOURCES / "RVDomain", SOURCES / "RVPacks"):
        n = 0
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            code = line.split("//", 1)[0]
            if IMPURE.search(INJECTED_DEFAULT.sub("", code)):
                n += 1
        if n:
            counts[rel(p)] = n
    errs = ratchet("core-purity", "Date()/FileManager/ProcessInfo in RVDomain or RVPacks (inject them instead)", counts, 0, rebaseline)
    return [e + " — take the clock, file system or environment as a parameter" for e in errs]


# ─── clock-injected: the decision core reads time only from its caller ──────

WALL_CLOCK = re.compile(
    r"\bDate\(\)|\bDate\.now\b|\bDate\.init\b|\bDate\(timeIntervalSinceNow"
    # The same reads with the type left out: `.now` with nothing before it
    # (`= .now`, `{ .now }`, `at: .now`), and `.init()` where a Date is wanted.
    r"|(?<![\w)\]}?!.])\.now\b"
    r"|\bDate\b[?!)]*\s*(?:=\s*\{?|\{)\s*(?:return\s+)?\.init\(\s*(?:\)|timeIntervalSinceNow\b)")
# A line may keep a wall-clock seam only with this marker and a reason.
CLOCK_SEAM = "// wall-clock seam:"
CLOCK_MODULES = ("RVDomain", "RVPolicy")
CLOCK_HELP = """  RVDomain and RVPolicy take time as a value, default arguments included:
    bad:  func typedRules(origin: TypedRuleOrigin, at now: Date = Date())
    good: func typedRules(origin: TypedRuleOrigin, at now: Date)
  The shell (RVCLI, RVService, rvd) reads its clock once and passes it in.
  A deliberate seam keeps `// wall-clock seam: <why>` on the same line."""


def check_clock_injected(_: bool) -> list[str]:
    errors = []
    for module in CLOCK_MODULES:
        for p in swift_files(SOURCES / module):
            text = p.read_text(encoding="utf-8", errors="replace")
            raw = text.splitlines()
            for i, line in enumerate(_code_only(text).splitlines(), 1):
                if WALL_CLOCK.search(line) and CLOCK_SEAM not in raw[i - 1]:
                    errors.append(f"{rel(p)}:{i}: reads the wall clock")
    return errors + [CLOCK_HELP] if errors else []


# ─── hook-wire: one deny sentence; never infer allow from nil deny text ─────

INDETERMINATE_SENTENCE = "could not finish evaluating this command"
NIL_ALLOW = re.compile(r"hostDenyText[^\n]*[!=]=\s*nil|nil\s*[!=]=[^\n]*hostDenyText")


def check_hook_wire(_: bool) -> list[str]:
    errors = []
    owners = [rel(p) for p in swift_files(SOURCES) if INDETERMINATE_SENTENCE in p.read_text(encoding="utf-8", errors="replace")]
    if owners != ["Sources/RVDomain/Display.swift"]:
        errors.append(f"the indeterminate sentence '{INDETERMINATE_SENTENCE}' must live only in Sources/RVDomain/Display.swift; found in {owners}")
    hook_paths = list(swift_files(SOURCES / "RVHooks")) + [SOURCES / "RVCLI" / "Commands" / "HookCommand.swift"]
    for p in hook_paths:
        if not p.exists():
            continue
        for n, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if NIL_ALLOW.search(line.split("//", 1)[0]):
                errors.append(f"{rel(p)}:{n}: never infer allow from a nil hostDenyText; switch on the Decision")
    return errors


# ─── corpus-landmines: near-misses agents keep breaking stay allow ──────────

LANDMINES = [
    "git push --force-with-lease",
    "git push --force-with-lease --force-if-includes",
    "git push origin feature--force",
    "git push origin feature-f",
    "git push origin main && echo done --force",
    'git commit -m "git push --force"',
    "git restore . --staged",
    "git restore file.txt --staged",
    'echo "git reset --hard"',
    "echo git reset --hard",
    'rg -n "rm -rf" README.md',
    "git log --grep='git reset --hard'",
    'git grep -n "rm -rf"',
    "git log -S'git reset --hard'",
    "tldr git reset --hard",
    "find . -name '*rm -rf*'",
    "git checkout -b feature",
]
CORPUS_FLOORS = {"deny.json": 135, "near-miss.json": 65}


def check_corpus_landmines(_: bool) -> list[str]:
    errors = []
    near = json.loads((CORPUS / "near-miss.json").read_text())["cases"]
    for cmd in LANDMINES:
        rows = [c for c in near if c.get("command", "") == cmd]
        if not rows:
            errors.append(f"near-miss.json lost landmine {cmd!r} — keep it as an allow row; fix the walker, not the corpus")
        elif not any(c.get("expected") == "allow" for c in rows):
            errors.append(f"near-miss.json landmine {cmd!r} no longer expects allow")
    for name, floor in CORPUS_FLOORS.items():
        n = len(json.loads((CORPUS / name).read_text())["cases"])
        if n < floor:
            errors.append(f"{name} has {n} cases, floor is {floor} — do not delete corpus rows to go green")
    return errors


# ─── agent-text-refs: agent-facing text may not point at things that don't exist

AGENT_TEXT = ["CLAUDE.md", "AGENTS.md", "CONTEXT.md", "VERIFY.md", "docs/swift.md", "docs/cli-style.md"]
PATH_LIKE = re.compile(r"`((?:Sources|Tests|Scripts|docs|spec|verify|\.github|\.claude|Fuzz|sdk|Resources|Packages)/[A-Za-z0-9_./*-]+|[A-Za-z0-9_-]+\.(?:md|swift|py|sh))`")
SKILL_REF = re.compile(r"`/?((?:swift|principle|codebase)-[a-z0-9-]+)`")
MD_LINK = re.compile(r"\]\(([^)#\s]+)(?:#[^)]*)?\)")


def agent_text_files() -> list[Path]:
    files = [ROOT / f for f in AGENT_TEXT if (ROOT / f).exists()]
    skills = ROOT / ".claude" / "skills"
    if skills.is_dir():
        files += sorted(skills.rglob("*.md"))
    return files


def ref_exists(target: str, base: Path) -> bool:
    target = target.rstrip("/.")
    if "*" in target:
        return any(ROOT.glob(target))
    for cand in (ROOT / target, base.parent / target):
        if cand.exists():
            return True
    # A bare file name (`Evaluate.swift`) counts if it exists anywhere tracked.
    if "/" not in target:
        if any(True for _ in base.parent.rglob(target)):
            return True
        return any(True for _ in ROOT.glob(f"Sources/**/{target}")) or any(True for _ in ROOT.glob(f"Tests/**/{target}")) or any(True for _ in ROOT.glob(f"Scripts/**/{target}"))
    return False


def check_agent_text_refs(_: bool) -> list[str]:
    skills_dir = ROOT / ".claude" / "skills"
    skill_names = {p.name for p in skills_dir.iterdir()} if skills_dir.is_dir() else set()
    errors = []
    for f in agent_text_files():
        text = f.read_text(encoding="utf-8", errors="replace")
        for n, line in enumerate(text.splitlines(), 1):
            if "must not exist" in line or "never add" in line.lower():
                continue
            for m in PATH_LIKE.finditer(line):
                if m.group(1).startswith(".claude/") and not m.group(1).startswith(".claude/skills"):
                    continue  # a path inside a protected workspace, not this repo
                if not ref_exists(m.group(1), f):
                    errors.append(f"{rel(f)}:{n}: `{m.group(1)}` does not exist")
            for m in MD_LINK.finditer(line):
                t = m.group(1)
                if t.startswith(("http://", "https://", "mailto:")):
                    continue
                if not (f.parent / t).exists() and not (ROOT / t).exists():
                    errors.append(f"{rel(f)}:{n}: link {t} does not exist")
            for m in SKILL_REF.finditer(line):
                if m.group(1) not in skill_names and not m.group(1).startswith("swift-6") and "." not in m.group(1):
                    errors.append(f"{rel(f)}:{n}: skill `{m.group(1)}` does not exist")
    return errors


# ─── allow-sites: every place that builds an allow verdict is on record ─────
#
# CLAUDE.md: fail closed; a false-positive fix must not add a happy-path-only
# allow. Each source file that writes `.allow` (or `Type.allow`) as a value
# is listed in Scripts/agent-rules/allow-sites.txt with how many sites it has
# and why allow is right there. A new file, or a listed file with more sites,
# fails until a person (not the author's agent) records the reason. Arms that
# only map one allow to another (`case .allow: return .allow`,
# `case "allow": self = .allow`) carry no new judgment and are not counted.

ALLOW_SITES = BASELINES / "allow-sites.txt"
_STRING = re.compile(r'"(?:\\.|[^"\\])*"')
_RAW_STRING = re.compile(r'(#+)"(?:[^"]|"(?!\1))*"\1')
_ALLOW_BARE = re.compile(r'(?<![\w)\]"?!])\.allow\b(?![\w-])')
_ALLOW_TYPED = re.compile(r'\b[A-Z]\w*(?:\.[A-Z]\w*)*\.allow\b(?![\w-])')
_ALLOW_COMPARE = re.compile(r'(?:[=!]=|\bcase)\s*$')  # `x == .allow`, `if/guard …, case .allow = y`
_ALLOW_SELF = {".allow", '"allow"'}
_ALLOW_MAP_BODY = re.compile(r'^\s*(?:return\s+|(?:self|\w+)\s*=\s*)?(?:[A-Z]\w*(?:\.[A-Z]\w*)*)?\.allow\s*$')


def _split_case(code: str) -> tuple[str, str] | None:
    """`case PATTERN: BODY` -> (PATTERN, BODY), splitting at the first ':' outside brackets."""
    m = re.match(r"^\s*case\s+", code)
    if not m:
        return None
    depth = 0
    for i in range(m.end(), len(code)):
        ch = code[i]
        if ch in "([":
            depth += 1
        elif ch in ")]":
            depth -= 1
        elif ch == ":" and depth == 0:
            return code[m.end():i].strip(), code[i + 1:]
    return code[m.end():].strip(), ""


def allow_site_lines(path: Path) -> list[int]:
    """Line numbers that write an allow value (not ones that only match on it)."""
    out: list[int] = []
    pending_map = False  # previous line was a bare `case .allow:` / `case "allow":`
    for n, line in enumerate(path.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
        raw = line.split("//", 1)[0]
        if not raw.strip():
            continue
        arm = _split_case(raw)
        body = arm[1] if arm else raw
        maps = pending_map or (arm is not None and arm[0] in _ALLOW_SELF)
        pending_map = arm is not None and arm[0] in _ALLOW_SELF and not arm[1].strip()
        body = _STRING.sub('""', body)
        if maps and _ALLOW_MAP_BODY.match(body):
            continue
        for rx in (_ALLOW_BARE, _ALLOW_TYPED):
            for m in rx.finditer(body):
                if _ALLOW_COMPARE.search(body[: m.start()]):
                    continue
                out.append(n)
    return out


def read_allow_sites() -> dict[str, tuple[int, str]]:
    out: dict[str, tuple[int, str]] = {}
    if not ALLOW_SITES.exists():
        return out
    for line in ALLOW_SITES.read_text().splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        head, _, reason = line.partition("|")
        path, _, count = head.strip().rpartition(" ")
        out[path] = (int(count), reason.strip())
    return out


def check_allow_sites(rebaseline: bool) -> list[str]:
    counts = {rel(p): len(s) for p in swift_files(SOURCES) if (s := allow_site_lines(p))}
    listed = read_allow_sites()
    if rebaseline:
        # Only ever tightens: drops files with no sites and lowers counts.
        kept = [f"{p} {min(c, listed[p][0])} | {listed[p][1]}" for p, c in sorted(counts.items()) if p in listed]
        header = [l for l in ALLOW_SITES.read_text().splitlines() if l.startswith("#")]
        ALLOW_SITES.write_text("\n".join(header + kept) + "\n")
        return []
    errors = []
    for path, n in sorted(counts.items()):
        allowed, reason = listed.get(path, (0, ""))
        if n > allowed:
            lines = ", ".join(str(x) for x in allow_site_lines(ROOT / path))
            errors.append(
                f"{path}: {n} allow site(s), {allowed} on record (lines {lines}) — fail closed: "
                "if this allow is right, add or raise the row in Scripts/agent-rules/allow-sites.txt "
                "with the reason; never allow on an error, timeout or unknown")
        elif not reason:
            errors.append(f"{path}: row in allow-sites.txt has no reason after '|'")
    for path in sorted(set(listed) - set(counts)):
        errors.append(f"{path}: listed in allow-sites.txt but writes no allow now — run --rebaseline")
    for path, n in sorted(counts.items()):
        if path in listed and n < listed[path][0]:
            errors.append(f"{path}: {n} allow site(s), {listed[path][0]} on record — lower the row (or --rebaseline)")
    return errors


# ─── unsafe-total: the number of concurrency escape hatches only goes down ──
#
# unsafe-concurrency above makes each hatch carry a comment; this one caps how
# many there are in Sources at all, per kind. Removing one means lowering the
# cap in the same change (`--rebaseline`), so the slack cannot be spent later.

UNSAFE_TOTAL = BASELINES / "unsafe-total.baseline"
UNSAFE_KINDS = {
    "unchecked-sendable": re.compile(r"@unchecked\s+Sendable"),
    "nonisolated-unsafe": re.compile(r"nonisolated\(unsafe\)"),
    "preconcurrency": re.compile(r"@preconcurrency"),
}


def check_unsafe_total(rebaseline: bool) -> list[str]:
    counts = {k: 0 for k in UNSAFE_KINDS}
    for p in swift_files(SOURCES):
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            code = line.split("//", 1)[0]
            for kind, rx in UNSAFE_KINDS.items():
                counts[kind] += len(rx.findall(code))
    base = read_baseline("unsafe-total")
    if rebaseline:
        write_baseline("unsafe-total", "concurrency escape hatches in Sources, per kind (only goes down)",
                       {k: min(v, base.get(k, v)) for k, v in counts.items()})
        return []
    errors = []
    for kind, n in counts.items():
        cap = base.get(kind)
        if cap is None:
            errors.append(f"{kind}: no cap in Scripts/agent-rules/unsafe-total.baseline")
        elif n > cap:
            errors.append(f"{kind}: {n} in Sources, cap {cap} — use an actor, a Mutex or a Sendable value type instead of a new escape hatch")
        elif n < cap:
            errors.append(f"{kind}: {n} in Sources, cap {cap} — lower the cap: python3 Scripts/agent-rules.py unsafe-total --rebaseline")
    return errors


# ─── concurrency-style: one way to share state (docs/plans/concurrency-json-plan.md) ─
#
# Stage C0 of the migration to Mutex/Atomic and checked Sendable. Each kind is
# a total over Sources that only goes down, like unsafe-total. A new NSLock, a
# queue used as a lock, or a new `*Box` class with @unchecked Sendable fails.

CONCURRENCY_STYLE_KINDS = {
    # Foundation locks and conditions; Synchronization.Mutex replaces them.
    "nslock": re.compile(r"\bNS(?:Recursive)?Lock\(\)|\bNSCondition\(\)"),
    # A serial queue's sync block used to guard state.
    "dispatch-sync": re.compile(r"\.sync\s*(?:\{|\(execute)"),
    # Out-parameter holders: return the value from the closure instead.
    "box-class": re.compile(r"\bclass\s+\w*Box\w*\s*(?:<[^>]*>)?\s*:[^{]*@unchecked\s+Sendable"),
}


def _total_ratchet(name: str, header: str, kinds: dict[str, "re.Pattern[str]"], rebaseline: bool, advice: str) -> list[str]:
    counts = {k: 0 for k in kinds}
    for p in swift_files(SOURCES):
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            code = line.split("//", 1)[0]
            for kind, rx in kinds.items():
                counts[kind] += len(rx.findall(code))
    base = read_baseline(name)
    if rebaseline:
        write_baseline(name, header, {k: min(v, base.get(k, v)) for k, v in counts.items()})
        return []
    errors = []
    for kind, n in counts.items():
        cap = base.get(kind)
        if cap is None:
            errors.append(f"{kind}: no cap in Scripts/agent-rules/{name}.baseline")
        elif n > cap:
            errors.append(f"{kind}: {n} in Sources, cap {cap} — {advice}")
        elif n < cap:
            errors.append(f"{kind}: {n} in Sources, cap {cap} — lower the cap: python3 Scripts/agent-rules.py {name} --rebaseline")
    return errors


def check_concurrency_style(rebaseline: bool) -> list[str]:
    return _total_ratchet(
        "concurrency-style", "Foundation locks, queue-as-lock and @unchecked Box classes in Sources (only goes down)",
        CONCURRENCY_STYLE_KINDS, rebaseline,
        "use Mutex<State> (Synchronization) or return the value from the closure instead")


# ─── unsafe-kept: the escape hatches that stay, each with its reason ─────────
#
# Scripts/agent-rules/unsafe-kept.txt lists `path | type | reason`. Every
# listed type must still be declared @unchecked Sendable in that file, so the
# list cannot go stale. (Stage C5 turns this around: a hatch not on the list
# fails.)

UNSAFE_KEPT = BASELINES / "unsafe-kept.txt"


def check_unsafe_kept(rebaseline: bool) -> list[str]:
    errors = []
    if not UNSAFE_KEPT.exists():
        return [f"{rel(UNSAFE_KEPT)} is missing"]
    for n, line in enumerate(UNSAFE_KEPT.read_text().splitlines(), 1):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        parts = [x.strip() for x in line.split("|")]
        if len(parts) != 3 or not all(parts):
            errors.append(f"unsafe-kept.txt:{n}: want `path | type | reason`")
            continue
        path, name, _ = parts
        src = ROOT / path
        if not src.exists():
            errors.append(f"unsafe-kept.txt:{n}: {path} does not exist")
            continue
        rx = re.compile(r"\b(?:class|struct|enum|extension)\s+" + re.escape(name) + r"\b[^{]*@unchecked\s+Sendable")
        code = "\n".join(code_part(l) for l in src.read_text(encoding="utf-8", errors="replace").splitlines())
        if not rx.search(code):
            errors.append(f"unsafe-kept.txt:{n}: {name} is no longer @unchecked Sendable in {path} — drop the line")
    return errors


# ─── untyped-json: [String: Any] and JSONSerialization only go down ─────────
#
# Stage J0. Per file; a file not in the baseline must have none. Use
# RVDomain.JSONValue to edit a document rv does not own, Codable for rv's own
# files, and PropertyListDecoder for plists.

UNTYPED_JSON = re.compile(r"\[String\s*:\s*Any\]|\bDictionary<String,\s*Any>|\bNSDictionary\b|\bJSONSerialization\b")


def code_part(line: str) -> str:
    """`line` without a trailing // comment. A // inside a string literal
    (a URL) is code, not a comment."""
    in_string = False
    i = 0
    while i < len(line):
        c = line[i]
        if c == "\\" and in_string:
            i += 2
            continue
        if c == '"':
            in_string = not in_string
        elif not in_string and line.startswith("//", i):
            return line[:i]
        i += 1
    return line


def check_untyped_json(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(SOURCES):
        n = 0
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            n += len(UNTYPED_JSON.findall(code_part(line)))
        if n:
            counts[rel(p)] = n
    errs = ratchet("untyped-json", "[String: Any] / NSDictionary / JSONSerialization uses per Sources file", counts, 0,
                   rebaseline, admit_new=False)
    return [e + " — use RVDomain.JSONValue, a Codable struct, or PropertyListDecoder" for e in errs]


# ─── one-json-type: one JSON value enum, in RVDomain ────────────────────────

JSON_TYPE_DECL = re.compile(r"\benum\s+(JSONValue|JSONSpellingValue)\b")


def check_one_json_type(rebaseline: bool) -> list[str]:
    outside = []
    for p in swift_files(SOURCES):
        if rel(p).startswith("Sources/RVDomain/"):
            continue
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            if JSON_TYPE_DECL.search(line.split("//", 1)[0]):
                outside.append(rel(p))
    base = read_baseline("one-json-type")
    if rebaseline:
        write_baseline("one-json-type", "JSON value enums declared outside RVDomain (only goes down)",
                       {"outside-rvdomain": min(len(outside), base.get("outside-rvdomain", len(outside)))})
        return []
    cap = base.get("outside-rvdomain", 0)
    if len(outside) > cap:
        return [f"{len(outside)} JSON value enums outside RVDomain, cap {cap}: {', '.join(outside)} — use RVDomain.JSONValue"]
    if len(outside) < cap:
        return [f"{len(outside)} outside RVDomain, cap {cap} — lower the cap: python3 Scripts/agent-rules.py one-json-type --rebaseline"]
    return []


# ─── Swift 6.4 idioms: docs/swift.md ─────────────────────────────────────────
#
# Each check below has a section in docs/swift.md with a good and a bad
# example from rv and the reason. The failure message names the section and
# the file:line of each site in the files this branch changed, so an agent
# that trips a check reads the guidance at the moment it applies.
#
# These count per module and only go down: code can move between files (a
# split of a long file, a rename) as long as the module total does not grow.

SWIFT_GUIDE = "docs/swift.md"
DECISION_CORE = ["RVDomain", "RVEngine", "RVHooks", "RVPolicy", "RVPacks"]

# What opens a comment or a string, whichever comes first on the line.
_OPENER = re.compile(r'//|/\*|(#*)("""|")')
_BLOCK_MARK = re.compile(r"/\*|\*/")
_STRING_BODIES: dict[str, re.Pattern[str]] = {}


def _string_body(quote: str, hashes: str) -> re.Pattern[str]:
    """A string's text up to and including its closing `quote` + `hashes`."""
    close = quote + hashes
    if close not in _STRING_BODIES:
        # In a raw string an escape is `\#`, and a bare backslash is itself.
        _STRING_BODIES[close] = re.compile(rf'(?:[^"\\]|\\{hashes}.|(?!{close}|\\{hashes}).)*{close}')
    return _STRING_BODIES[close]


def code_lines(path: Path) -> list[str]:
    """The file's lines with comments removed and string literals blanked,
    including multi-line \"\"\" strings and /* */ comments. Line numbers are
    kept: line i of the result is line i + 1 of the file."""
    out: list[str] = []
    multi: re.Pattern[str] | None = None  # what ends the open multi-line string
    depth = 0  # of /* */ comments, which nest
    for line in path.read_text(encoding="utf-8", errors="replace").splitlines():
        code, i = "", 0
        while i < len(line):
            if depth:
                mark = _BLOCK_MARK.search(line, i)
                i = mark.end() if mark else len(line)
                if mark:
                    depth += 1 if mark[0] == "/*" else -1
                continue
            if multi:
                end = multi.match(line, i) if '"""' in line else None
                i = end.end() if end else len(line)
                if end:
                    multi = None
                continue
            opener = _OPENER.search(line, i)
            if not opener:
                code += line[i:]
                break
            code += line[i:opener.start()]
            i = opener.end()
            if opener[0] == "//":
                break
            if opener[0] == "/*":
                code, depth = code + " ", 1
                continue
            # Three quotes open a multi-line string only at the end of a line;
            # `#"""` before other text is a raw one-line string that starts with quotes.
            hashes, quote = opener[1], opener[2]
            if quote == '"""' and line[i:].strip():
                quote, i = '"', opener.start(2) + 1
            body = _string_body(quote, hashes)
            closed = body.match(line, i)
            if quote == '"""':
                multi, i = body, len(line)
                code += '""'
            elif closed:
                i = closed.end()
                code += '""'
            else:  # a quote inside a regex literal, or the tail of a string with a string in its `\(…)`
                code += '"'
        out.append(code)
    return out


def _line_of(text: str, offset: int) -> int:
    return text.count("\n", 0, offset) + 1


_CHANGED: set[str] | None = None


def changed_files() -> set[str]:
    """Swift files this branch touches (vs origin/main), plus uncommitted ones."""
    global _CHANGED
    if _CHANGED is None:
        import subprocess

        def git(*args: str) -> str:
            r = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True)
            return r.stdout if r.returncode == 0 else ""

        base = git("merge-base", "HEAD", "origin/main").strip()
        names = git("diff", "--name-only", base).splitlines() if base else []
        names += [l[3:] for l in git("status", "--porcelain", "--untracked-files=all").splitlines()]
        _CHANGED = {n.strip() for n in names if n.strip().endswith(".swift")}
    return _CHANGED


def _module_ratchet(name: str, header: str, sites: dict[str, list[str]], rebaseline: bool,
                    advice: str, check: str = "") -> list[str]:
    """sites: module -> ["path:line", …]. Each module's total only goes down.
    check: what to run to lower a cap, when it is not `name`."""
    counts = {m: len(s) for m, s in sites.items()}
    base = read_baseline(name)
    if rebaseline:
        write_baseline(name, header, {m: min(n, base.get(m, n)) for m, n in counts.items()})
        return []
    errors = []
    changed = changed_files()
    for module, n in sorted(counts.items()):
        cap = base.get(module)
        if cap is None:
            errors.append(f"{module}: no cap in Scripts/agent-rules/{name}.baseline")
        elif n > cap:
            errors.append(f"{module}: {n}, cap {cap} — {advice}")
            mine = [s for s in sites[module] if s.rpartition(":")[0] in changed] or sites[module]
            errors += [f"  {s}" for s in mine[:20]]
            if len(mine) > 20:
                errors.append(f"  … {len(mine) - 20} more")
        elif n < cap:
            errors.append(f"{module}: {n}, cap {cap} — good: lower the cap with "
                          f"python3 Scripts/agent-rules.py {check or name} --rebaseline")
    return errors


def _sites(modules: list[str], find) -> dict[str, list[str]]:
    """Run find(path, code_lines) -> [line numbers] over each module's files."""
    out: dict[str, list[str]] = {}
    for m in modules:
        hits: list[str] = []
        root = SOURCES / m if (SOURCES / m).is_dir() else ROOT / "Tests" / m
        for p in swift_files(root):
            hits += [f"{rel(p)}:{n}" for n in find(p, code_lines(p))]
        out[m] = hits
    return out


# typed-throws: the decision core declares what it throws (SE-0413).
# `throws`, `throws(Error)` and `throws(any Swift.Error)` are all untyped.
# Codable's own requirements (`init(from: Decoder)`, `encode(to: Encoder)`)
# and `rethrows` are not counted.
UNTYPED_THROWS = re.compile(r"\bthrows\b(?!\s*\()|\bthrows\s*\(\s*(?:any\s+)?(?:Swift\s*\.\s*)?Error\s*\)")
DECL_START = re.compile(r"\b(?:init|func|subscript)\b")
CODABLE_PARAM = re.compile(r"\bfrom\s+\w+\s*:\s*(?:any\s+)?(?:Swift\.)?Decoder\b"
                           r"|\bto\s+\w+\s*:\s*(?:any\s+)?(?:Swift\.)?Encoder\b")


def untyped_throws_lines(_: Path, lines: list[str]) -> list[int]:
    text = "\n".join(lines)
    out = []
    for m in UNTYPED_THROWS.finditer(text):
        starts = [d.start() for d in DECL_START.finditer(text, max(0, m.start() - 600), m.start())]
        if starts and CODABLE_PARAM.search(text, starts[-1], m.start()):
            continue
        out.append(_line_of(text, m.start()))
    return out


def check_typed_throws(rebaseline: bool) -> list[str]:
    return _module_ratchet(
        "typed-throws", "untyped `throws` per decision-core module (only goes down)",
        _sites(DECISION_CORE, untyped_throws_lines), rebaseline,
        f"declare `throws(YourError)` so callers switch over every failure; {SWIFT_GUIDE}#typed-throws")


# swallowed-errors: `try?`, and a catch that does nothing or returns nil,
# turn a failure into "no answer", which must never be read as allow. A
# `try?` whose line (or the line above) says `// swallow: <why nil is safe>`
# is on record and not counted.
TRY_OPTIONAL = re.compile(r"\btry\?")
# Every form of catch, one that names its error included: `catch is any Error`
# takes everything, and `catch TypedRuleStoreError.invalidFile { return nil }`
# around a load reads an unreadable policy as no policy.
EMPTY_CATCH = re.compile(r"\bcatch\b[^{]*\{\s*(?:return\s+nil\s*)?\}")


def swallowed_lines(path: Path, lines: list[str]) -> list[int]:
    raw = path.read_text(encoding="utf-8", errors="replace").splitlines()
    out = []
    for i, code in enumerate(lines):
        for _ in TRY_OPTIONAL.finditer(code):
            if "// swallow:" in raw[i] or (i and raw[i - 1].strip().startswith("// swallow:")):
                continue
            out.append(i + 1)
    text = "\n".join(lines)
    for m in EMPTY_CATCH.finditer(text):
        first, last = _line_of(text, m.start()), _line_of(text, m.end())
        # A catch with `// swallow:` inside it (or on a line of its own above it)
        # is on record too; the note of the statement before it is not its own.
        if any("// swallow:" in raw[n - 1] for n in range(first, last + 1)):
            continue
        if first > 1 and raw[first - 2].strip().startswith("// swallow:"):
            continue
        out.append(first)
    return sorted(out)


def check_swallowed_errors(rebaseline: bool) -> list[str]:
    return _module_ratchet(
        "swallowed-errors", "`try?` and empty or nil-returning catches per decision-core module (only goes down)",
        _sites(DECISION_CORE, swallowed_lines), rebaseline,
        "catch the typed error and end in deny or indeterminate, keep the error beside the value, or say "
        f"`// swallow: <why nil is safe>`; {SWIFT_GUIDE}#no-swallowed-errors")


# engine-regex: a regex rv writes compiles through `EngineRegex`, whose
# queries throw the typed compile error or take a stated `whenBroken:`
# answer. `range(of:options: .regularExpression)` reads a pattern that does
# not compile as "no match", which is how the interpreter scans' `matches`
# would have called a suspect program clean; `try? NSRegularExpression(...)`
# leaves the same reading to each caller. ICUPatternEngine is the one place
# that builds an NSRegularExpression. Every EngineRegex or CallPattern
# constant (static or file-level, however its type is spelled) is listed in
# `EngineRegex.catalog`, which EngineRegexTests compiles.
RAW_REGEX = re.compile(r"\bNSRegularExpression\s*\(|\.regularExpression\b|\btry\s*\?\s*Regex\s*\(")
_REGEX_TYPE = r"(?:EngineRegex|CallPattern)"
STATIC_ENGINE_REGEX = re.compile(
    # `static let`, or a `let` at the start of a line (a local one is indented).
    r"(?:\bstatic\s+|^(?:(?:public|package|internal|private|fileprivate|nonisolated)\s+)*)(?:let|var)\s+(\w+)\s*"
    rf"(?::\s*{_REGEX_TYPE}\s*=\s*(?:{_REGEX_TYPE}\s*)?(?:\.\s*init\s*)?\("
    rf"|=\s*{_REGEX_TYPE}\s*(?:\.\s*init\s*)?\()", re.M)
REGEX_HOME = "Sources/RVEngine/ICUPatternEngine.swift"
CATALOG_FILE = SOURCES / "RVEngine" / "EngineRegex.swift"


def check_engine_regex(rebaseline: bool) -> list[str]:
    errors = []
    statics: list[tuple[str, str]] = []
    for module in DECISION_CORE:
        for p in swift_files(SOURCES / module):
            lines = code_lines(p)
            for n, code in enumerate(lines, 1):
                if RAW_REGEX.search(code) and rel(p) != REGEX_HOME:
                    errors.append(
                        f"{rel(p)}:{n}: build the regex with `EngineRegex(pattern)` (RVEngine) and pass "
                        "`whenBroken:` the answer that keeps the command checked, or catch its typed "
                        "PatternCompileError; a regex that does not compile must never read as no match")
            text = "\n".join(lines)
            statics += [(m.group(1), f"{rel(p)}:{_line_of(text, m.start(1))}") for m in STATIC_ENGINE_REGEX.finditer(text)]
    catalog = CATALOG_FILE.read_text(encoding="utf-8") if CATALOG_FILE.exists() else ""
    listed = set(re.findall(r'\(\s*"(\w+)"\s*,', catalog))
    for name, where in statics:
        if name not in listed:
            errors.append(f"{where}: static pattern `{name}` is not in EngineRegex.catalog "
                          f"({rel(CATALOG_FILE)}); add (\"{name}\", …) so EngineRegexTests compiles it")
    return errors


# verdict-default: a switch whose cases name a verdict (allow, deny, ask,
# indeterminate, tuples included) lists every case; `default:` would decide
# what the next verdict case means without anyone seeing it.
VERDICT_MODULES = DECISION_CORE + ["RVService", *ISOLATION_MODULES, "RVMCP"]
VERDICT_IN_CASE = re.compile(r"\.(?:allow|deny|ask|indeterminate)\b")
DEFAULT_ARM = re.compile(r"(?:^|[;{}])\s*default\s*:", re.M)


def _open_brace_before(text: str, pos: int) -> int:
    depth = 0
    for i in range(pos - 1, -1, -1):
        c = text[i]
        if c == "}":
            depth += 1
        elif c == "{":
            if depth == 0:
                return i
            depth -= 1
    return -1


def _close_brace_after(text: str, open_at: int) -> int:
    depth = 0
    for i in range(open_at, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return len(text)


def verdict_default_lines(_: Path, lines: list[str]) -> list[int]:
    text = "\n".join(lines)
    out = []
    for m in DEFAULT_ARM.finditer(text):
        at = text.index("default", m.start())
        open_at = _open_brace_before(text, at)
        if open_at < 0 or not re.search(r"\bswitch\b[^{}]*$", text[max(0, open_at - 400):open_at]):
            continue
        body = text[open_at + 1:_close_brace_after(text, open_at)]
        flat, depth = [], 0  # the switch's own arms, nested blocks removed
        for c in body:
            if c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
            elif depth == 0:
                flat.append(c)
        arms = re.findall(r"\bcase\b([^:]*(?:::[^:]*)*):", "".join(flat))
        if any(VERDICT_IN_CASE.search(a) for a in arms):
            out.append(_line_of(text, at))
    return out


def check_verdict_default(rebaseline: bool) -> list[str]:
    return _module_ratchet(
        "verdict-default", "`default:` arms in switches over allow/deny/ask/indeterminate (only goes down)",
        _sites(VERDICT_MODULES, verdict_default_lines), rebaseline,
        f"list every verdict case instead of `default:`; {SWIFT_GUIDE}#exhaustive-verdicts")


# modern-idioms: older spellings with a direct 6.x replacement, per module
# over Sources and Tests.
EXPECT_ANY_ERROR = re.compile(
    r"#(?:expect|require)\(\s*throws:\s*\(?\s*(?:any\s+)?(?:Swift\s*\.\s*)?Error\s*\)?\s*\.self")
FILTER_CALL = re.compile(r"\.filter\s*(?=[({])")


def filter_count_lines(_: Path, lines: list[str]) -> list[int]:
    """`.filter { … }.count` / `.filter(f).count`, braces balanced across lines."""
    text = "\n".join(lines)
    out = []
    for m in FILTER_CALL.finditer(text):
        i, depth = m.end(), 0
        while i < len(text):
            c = text[i]
            if c in "({":
                depth += 1
            elif c in ")}":
                depth -= 1
                if depth == 0:
                    i += 1
                    # `.filter(f) { … }` is not a shape rv uses; a trailing closure ends here too
                    break
            i += 1
        if re.match(r"\s*\.count\b(?!\s*\()", text[i:]):
            out.append(_line_of(text, m.start()))
    return out


def expect_any_error_lines(_: Path, lines: list[str]) -> list[int]:
    text = "\n".join(lines)
    return [_line_of(text, m.start()) for m in EXPECT_ANY_ERROR.finditer(text)]


def _all_modules() -> list[str]:
    return sorted({p.name for p in SOURCES.iterdir() if p.is_dir()} |
                  {p.name for p in (ROOT / "Tests").iterdir() if p.is_dir()})


def check_modern_idioms(rebaseline: bool) -> list[str]:
    errors = []
    for kind, find, advice in (
        ("filter-count", filter_count_lines, "write `xs.count { … }` (SE-0220)"),
        ("expect-any-error", expect_any_error_lines, "name the error type or value the code must throw"),
    ):
        sites = {m: s for m, s in _sites(_all_modules(), find).items() if s}
        name = f"modern-idioms-{kind}"
        base = read_baseline(name)
        for m in base:  # a module that reached zero still reports its stale cap
            sites.setdefault(m, [])
        errors += _module_ratchet(name, f"`{kind}` sites per module (only goes down)", sites, rebaseline,
                                  f"{advice}; {SWIFT_GUIDE}#idioms", check="modern-idioms")
    return errors


# ─── memory-safety: strict memory safety only spreads (SE-0458) ──────────────
#
# Modules built with `memorySafe` in Package.swift (strictMemorySafety, its
# warnings as errors) are listed in memory-safe-modules.txt and must stay so.
# In them every `unsafe` expression and `@safe` attribute sits under an
# `// unsafe:` comment that says why it holds. Modules not converted yet get a
# per-module cap on unsafe-API spellings, which only goes down.

MEMORY_SAFE_LIST = BASELINES / "memory-safe-modules.txt"
MEMORY_SAFE_SETTINGS = (".strictMemorySafety()", '.treatWarning("StrictMemorySafety", as: .error)')
UNSAFE_API = re.compile(
    r"\b(?:Unsafe\w*Pointer|withUnsafe\w*|unsafeBitCast|unsafeDowncast|OpaquePointer|Unmanaged"
    r"|withMemoryRebound|assumingMemoryBound|bindMemory|unsafeAddress)\b|\.pointee\b"
)
# The `unsafe` effect marker anywhere in an expression, and `@safe`, which
# vouches for a whole declaration. Not `@unsafe`, `nonisolated(unsafe)`
# (removed before matching), identifiers such as `unsafeFlags`, or a
# `case unsafe` that ends its line.
UNSAFE_MARK = re.compile(r"(?<![\w@.$])unsafe(?=\s+[\w$&(\[!\"\\#.{])|@safe\b")
NONISOLATED_UNSAFE = re.compile(r"nonisolated\s*\(\s*unsafe\s*\)")
# A `//` comment (not a `///` doc comment) that starts with `unsafe:` and says something.
UNSAFE_REASON = re.compile(r"(?<!/)//(?!/)\s*unsafe:\s*\S")
UNSAFE_REASON_REACH = 30


def _swift_code_lines(text: str, blank_strings: bool = True) -> list[tuple[str, str]]:
    """(code, comment) per line: string literal contents blanked (multi-line
    included), `/* */` comments dropped, `//` comment text split off."""
    out = []
    in_block = in_multi = False
    for line in text.splitlines():
        code, comment, i = [], "", 0
        while i < len(line):
            if in_block:
                end = line.find("*/", i)
                if end < 0:
                    i = len(line)
                    break
                in_block, i = False, end + 2
            elif in_multi:
                end = line.find('"""', i)
                if end < 0:
                    i = len(line)
                    break
                in_multi, i = False, end + 3
                code.append('""')
            elif line.startswith('"""', i):
                in_multi, i = True, i + 3
            elif line[i] == '"':
                j = i + 1
                while j < len(line) and line[j] != '"':
                    j += 2 if line[j] == "\\" else 1
                code.append('""' if blank_strings else line[i:j + 1])
                i = j + 1
            elif line.startswith("/*", i):
                in_block, i = True, i + 2
            elif line.startswith("//", i):
                comment = line[i:]
                break
            else:
                code.append(line[i])
                i += 1
        out.append(("".join(code), comment))
    return out


def _target_blocks() -> dict[str, str]:
    """Each target's declaration in Package.swift, comments and strings blanked,
    from `.target(` to its closing paren."""
    raw = (ROOT / "Package.swift").read_text(encoding="utf-8")
    text = "\n".join(code for code, _ in _swift_code_lines(raw, blank_strings=False))
    blocks = {}
    for m in re.finditer(r"\.(?:target|executableTarget|testTarget)\(\s*name:\s*\"([^\"]+)\"", text):
        name, depth, i = m.group(1), 0, text.index("(", m.start())
        while i < len(text):
            depth += {"(": 1, ")": -1}.get(text[i], 0)
            if depth == 0:
                break
            i += 1
        blocks[name] = text[m.start():i + 1]
    return blocks


def check_memory_safety(rebaseline: bool) -> list[str]:
    errors = []
    package = (ROOT / "Package.swift").read_text(encoding="utf-8")
    definition = re.search(r"let\s+memorySafe\s*:\s*\[SwiftSetting\]\s*=\s*\[(.*?)\]\s*\n", package, re.S)
    if definition is None or not all(setting in definition.group(1) for setting in MEMORY_SAFE_SETTINGS):
        errors.append("Package.swift: `memorySafe` must be [" + ", ".join(MEMORY_SAFE_SETTINGS) + "]")
    listed = [l.strip() for l in MEMORY_SAFE_LIST.read_text().splitlines()
              if l.strip() and not l.startswith("#")] if MEMORY_SAFE_LIST.exists() else []
    strict = {name for name, block in _target_blocks().items() if re.search(r"\bmemorySafe\b", block)}
    errors += [f"{m}: listed in Scripts/agent-rules/memory-safe-modules.txt but its target in Package.swift "
               f"lacks `memorySafe` — strict memory safety never comes off a module" for m in listed if m not in strict]
    errors += [f"{m}: builds with `memorySafe` but is not in Scripts/agent-rules/memory-safe-modules.txt — add it"
               for m in sorted(strict - set(listed))]
    counts: dict[str, int] = {}
    for module_dir in sorted(p for p in SOURCES.iterdir() if p.is_dir()):
        module = module_dir.name
        for p in swift_files(module_dir):
            lines = _swift_code_lines(p.read_text(encoding="utf-8", errors="replace"))
            if module in strict:
                last_reason = -UNSAFE_REASON_REACH - 1
                for i, (code, comment) in enumerate(lines):
                    if UNSAFE_REASON.search(comment):
                        last_reason = i
                    if UNSAFE_MARK.search(NONISOLATED_UNSAFE.sub("", code)) and i - last_reason > UNSAFE_REASON_REACH:
                        errors.append(f"{rel(p)}:{i + 1}: `unsafe` without an `// unsafe: <why>` comment in the "
                                      f"{UNSAFE_REASON_REACH} lines above — say why it holds")
            else:
                counts[module] = counts.get(module, 0) + sum(len(UNSAFE_API.findall(code)) for code, _ in lines)
    counts = {k: v for k, v in counts.items() if v > 0}
    base = read_baseline("memory-safety")
    if rebaseline:
        # Never loosen, never admit a module the baseline did not cap.
        write_baseline("memory-safety", "unsafe-API spellings per module not yet strict (only goes down)",
                       {k: min(v, base[k]) if base else v for k, v in counts.items() if k in base or not base})
        return errors
    for module, n in sorted(counts.items()):
        cap = base.get(module, 0)
        if n > cap:
            errors.append(f"{module}: {n} unsafe-API uses, cap {cap} — use Span/RawSpan or a safe API, or mark the "
                          f"module strict")
        elif n < cap:
            errors.append(f"{module}: {n} unsafe-API uses, cap {cap} — lower the cap: "
                          f"python3 Scripts/agent-rules.py memory-safety --rebaseline")
    for module, cap in sorted(base.items()):
        if module not in counts and cap > 0:
            errors.append(f"{module}: 0 unsafe-API uses, cap {cap} — lower the cap: "
                          f"python3 Scripts/agent-rules.py memory-safety --rebaseline")
    return errors


# ─── comparable-law: every hand-written `<` is tested for its laws ───────────
#
# Swift's sort/min/max and Set-then-sort assume `<` is a strict total order
# that agrees with `==`. A `<` that skips a field `==` compares makes unequal
# values tie, and their order then hangs on input (or Set) order. Each type
# with a hand-written `<` needs a test that runs
# RVTestLaws.strictTotalOrderViolations on samples of it.

TESTS = ROOT / "Tests"
# `static func < (lhs: T`, `func <(_ a: T`, `borrowing T`, across newlines.
LESS_THAN = re.compile(r"\bfunc\s*<\s*\(\s*(?:_\s+)?\w+\s*:\s*(?:(?:borrowing|consuming|inout)\s+)?([\w.]+)")
# Any modifiers or attributes may precede the keyword; only the name matters.
TYPE_DECL = re.compile(r"(?<![\w.])(?:struct|enum|class|actor|extension)\s+([A-Za-z_][\w.]*)")
COMPARABLE_LAW_HELP = """
  every hand-written `<` needs a law test in its module's test target
  (Tests/<Module>Tests, kit: Tests/RVTestLaws/ComparableLaws.swift):
    bad:  static func < (l: Self, r: Self) -> Bool { (l.kind, l.detail) < (r.kind, r.detail) }
          // == also compares severity: two unequal findings tie
    good: static func < (l: Self, r: Self) -> Bool {
              (l.kind, l.detail, l.severity) < (r.kind, r.detail, r.severity)
          }
          @Test func laws() { #expect(strictTotalOrderViolations(samples) == []) }
  Name the type as the test must spell it (nested: Outer.Inner). Add
  "RVTestLaws" to the test target and include near-equal samples (pairs
  that differ in one field). See Tests/RVPolicyTests/ComparableLawTests.swift."""


def _code_only(text: str) -> str:
    """Blank out // comments and string literals, keeping offsets and newlines."""
    return re.sub(r'//[^\n]*|"(?:\\.|[^"\\\n])*"', lambda m: " " * len(m.group(0)), text)


def comparable_types() -> list[tuple[str, str, str]]:
    """(module, qualified type name, file:line) for each hand-written `<` in Sources."""
    found = []
    for p in swift_files(SOURCES):
        module = p.relative_to(SOURCES).parts[0]
        code = _code_only(p.read_text(encoding="utf-8", errors="replace"))
        # Type nesting by brace depth: a declaration's name applies from its
        # first `{` to the matching `}`.
        opens = {m.start(): m.group(1) for m in TYPE_DECL.finditer(code)
                 if m.group(1) not in ("func", "var", "let", "subscript", "init")}
        stack: list[tuple[str, int]] = []
        depth, pending, path_at = 0, None, {}
        for i, ch in enumerate(code):
            if i in opens:
                pending = opens[i]
            if ch == "{":
                depth += 1
                if pending is not None:
                    stack.append((pending, depth))
                    pending = None
            elif ch == "}":
                if stack and stack[-1][1] == depth:
                    stack.pop()
                depth -= 1
            path_at[i] = ".".join(name for name, _ in stack)
        for m in LESS_THAN.finditer(code):
            enclosing = path_at.get(m.start(), "")
            name = m.group(1)
            if name == "Self":
                name = enclosing
            elif enclosing and enclosing.split(".")[-1] == name.split(".")[0]:
                # `Health` inside `MCPGlance.Health` -> `MCPGlance.Health`.
                outer = enclosing.rsplit(".", 1)[0] if "." in enclosing else ""
                name = f"{outer}.{name}".strip(".")
            line = code.count("\n", 0, m.start()) + 1
            found.append((module, name, f"{rel(p)}:{line}"))
    return found


def check_comparable_law(_: bool) -> list[str]:
    law_text: dict[str, str] = {}
    for p in swift_files(TESTS):
        parts = p.relative_to(TESTS).parts
        text = p.read_text(encoding="utf-8", errors="replace")
        if parts[0] != "RVTestLaws" and "strictTotalOrderViolations(" in text:
            law_text[parts[0]] = law_text.get(parts[0], "") + "\n" + text
    errors = []
    for module, name, where in comparable_types():
        text = law_text.get(f"{module}Tests", "")
        if re.search(rf"(?<![\w.]){re.escape(name)}\b", text) is None:
            errors.append(f"{where}: {name} has a hand-written < and no strictTotalOrderViolations "
                          f"test in Tests/{module}Tests naming {name}")
    if errors:
        errors.append(COMPARABLE_LAW_HELP)
    return errors


# ─── lock-body-length: the logic a lock guards lives in a pure value ────────

LOCK_CALL = re.compile(r"\.withLock(?:IfAvailable)?\s*(?:\(\s*)?\{")
# Inner lines a withLock closure may span: enough for a call, a guard and a
# return, not for a state machine.
LOCK_BODY_MAX = 4
LOCK_BODY_HELP = """  The lock guards a value; the logic belongs in that value's mutating
  method, which law tests drive without threads (Tests/RVTestLaws/ReducerLaws.swift).
    bad:  state.withLock { state in
              if state.inFlight.contains(id) { return false }
              if let last = state.last[id], now - last < interval { return false }
              state.inFlight.insert(id)
              state.last[id] = now
              return true
          }
    good: struct ProposalPrompts: Sendable, Equatable {
              mutating func begin(_ id: ProposalID, now: Date) -> Bool { ... }
          }
          state.withLock { $0.begin(id, now: now) }
  Resume continuations and call out after the lock: return them from the
  method (see AdmissionLedger in Sources/RVService/HookAdmission.swift).
  The baseline is keyed by the type that holds the lock call, so moving a
  type to another file keeps its entry; a new type starts at 0."""


def _enclosing_types(code: str, at: list[int]) -> list[str]:
    """The qualified type (`Outer.Inner`) around each offset in `at`
    (ascending); "" at file scope. An extension counts as its type."""
    opens = {m.start(): m.group(1) for m in TYPE_DECL.finditer(code)
             if m.group(1) not in ("func", "var", "let", "subscript", "init")}
    wanted, out = iter(at), []
    target = next(wanted, None)
    stack: list[tuple[str, int]] = []
    depth, pending = 0, None
    for i, ch in enumerate(code):
        if target is None:
            break
        if i == target:
            out.append(".".join(name for name, _ in stack))
            target = next(wanted, None)
        pending = opens.get(i, pending)
        if ch == "{":
            depth += 1
            if pending is not None:
                stack.append((pending, depth))
                pending = None
        elif ch == "}":
            if stack and stack[-1][1] == depth:
                stack.pop()
            depth -= 1
    return out


def lock_bodies(text: str) -> list[tuple[str, int, int]]:
    """(enclosing type, line, inner line count) of each lock closure in `text`."""
    code = _code_only(text)
    calls = list(LOCK_CALL.finditer(code))
    found = []
    for m, owner in zip(calls, _enclosing_types(code, [m.start() for m in calls])):
        depth, i = 0, m.end() - 1
        while i < len(code):
            if code[i] == "{":
                depth += 1
            elif code[i] == "}":
                depth -= 1
                if depth == 0:
                    break
            i += 1
        first = code.count("\n", 0, m.start()) + 1
        last = code.count("\n", 0, i) + 1
        found.append((owner, first, max(0, last - first - 1)))
    return found


def check_lock_body_length(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    where: dict[str, list[str]] = {}
    for p in swift_files(SOURCES):
        for owner, line, n in lock_bodies(p.read_text(encoding="utf-8", errors="replace")):
            if n > LOCK_BODY_MAX:
                key = owner or p.name  # a free function: its file
                counts[key] = counts.get(key, 0) + 1
                where.setdefault(key, []).append(f"{rel(p)}:{line} ({n} lines)")
    errs = ratchet("lock-body-length",
                   f"withLock closures over {LOCK_BODY_MAX} inner lines, by enclosing type", counts, 0, rebaseline)
    if not errs:
        return []
    out = []
    for e in errs:
        name = e.split(":", 1)[0]
        out.append(e + " — move the logic into the guarded value: " + ", ".join(where.get(name, [])))
    return out + [LOCK_BODY_HELP]


# ─── rule-name-sniff: a rule's meaning is a type, not its name ──────────────
# Bad:   if rule.pattern.contains("push-force") || rule.pattern.hasPrefix("push-main") { … }
#        guard ruleID.pack.rawValue.hasPrefix("database.") else { … }
# Good:  if RuleEffect.of(rule).contains(.forcePush) { … }
#        guard ruleID.pack.isIn(namespace: "database") else { … }
# A renamed rule, or a custom pack that names one differently, silently
# changes what a substring test decides. Add a case to RuleEffect
# (Sources/RVDomain/RuleEffect.swift) and list the bundled rules there.

RULE_NAME_SNIFF = re.compile(
    r"\b(?:pattern|patternName|pack|packID)(?:\.rawValue)?\.(?:hasPrefix|hasSuffix|contains)\(\s*\""
)
# The same test through a local: `let name = ruleID.pattern` … `name.hasPrefix("rm-")`.
_RULE_NAME = r"(?:\.pattern|\bpatternName|\.(?:pack|packID)\.rawValue)"
RULE_NAME_LOCAL = re.compile(r"\b(?:let|var)\s+(\w+)\s*(?::\s*String\s*)?=\s*[\w.]*" + _RULE_NAME + r"(?![\w.(])")
RULE_NAME_SWITCH = re.compile(r"\bswitch\s+[\w.]*" + _RULE_NAME + r"\s*\{")
RULE_NAME_HOME = "Sources/RVDomain/RuleEffect.swift"


def _strip_comments(text: str) -> str:
    """Blank // comments, keep strings, offsets and newlines."""
    return "\n".join(code_part(line).ljust(len(line)) for line in text.split("\n"))


def _block_end(code: str, start: int) -> int:
    """The offset of the `}` that closes the block `start` is in, or the end."""
    depth = 0
    for i in range(start, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth < 0:
                return i
    return len(code)


def rule_name_sniffs(text: str) -> int:
    """How often `text` reads a rule's or pack's meaning out of its name."""
    found = sum(1 for line in text.splitlines() if RULE_NAME_SNIFF.search(code_part(line)))
    code, spelled = _code_only(text), _strip_comments(text)
    for m in RULE_NAME_LOCAL.finditer(code):
        name = m.group(1)
        if name in ("pattern", "patternName", "pack", "packID"):
            continue  # RULE_NAME_SNIFF counts these
        scope = spelled[m.end():_block_end(code, m.end())]
        found += len(re.findall(rf"(?<![\w.]){name}\.(?:hasPrefix|hasSuffix|contains)\(\s*\"", scope))
        found += len(re.findall(rf"\bswitch\s+{name}\s*\{{[^}}]*?\bcase\s+\"", scope))
    for m in RULE_NAME_SWITCH.finditer(code):
        if re.search(r"\bcase\s+\"", spelled[m.end():_block_end(code, m.end())]):
            found += 1
    return found


def check_rule_name_sniff(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(SOURCES):
        if rel(p) == RULE_NAME_HOME:
            continue
        n = rule_name_sniffs(p.read_text(encoding="utf-8", errors="replace"))
        if n:
            counts[rel(p)] = n
    errs = ratchet("rule-name-sniff", "name tests on rule pattern / pack names outside RuleEffect.swift",
                   counts, 0, rebaseline, admit_new=False)
    advice = (" — ask RuleEffect.of(rule).contains(.forcePush) (or PackID.isIn(namespace:) / isRVOwned)"
              " instead of rule.pattern.contains(\"push-force\"), a local holding the name, or `switch rule.pattern`;"
              " add a RuleEffect case if none fits")
    return [e + advice for e in errs]


# ─── floor-shape: every verdict floor goes through VerdictFloor.hold ───────
# Bad:   static func tighten(_ r: EvaluationResult, command: ShellCommand) -> EvaluationResult {
#            guard case .allow = r.decision, launches(command) else { return r }
#            return EvaluationResult(outcome: .deny(deny, matched: nil), …)
#        }
# Good:  static func tighten(_ r: EvaluationResult, command: ShellCommand) -> EvaluationResult {
#            guard case .allow = r.decision, launches(command) else { return r }
#            return VerdictFloor.hold(r, EvaluationResult(outcome: .deny(deny, matched: nil), …))
#        }
# hold keeps the original when the proposal would turn a stop into allow, or
# a pinned deny or an indeterminate into an unlockable deny
# (RVDomain/VerdictFloor.swift). Every function with an EvaluationResult
# parameter that returns one is a floor. It passes when either
#   - it returns only that parameter or `VerdictFloor.hold(<parameter>, …)`;
#   - its first statement alone is `guard <parameter>.decision == .allow else
#     { return <parameter> }`: past it there is no stop left to loosen;
#   - it only hands the parameter on to other floors and returns the last
#     one's answer (each is checked itself).
# A function named proposed… computes a proposal and is wrapped by its
# caller. One that returns an optional is a finding its caller folds in.

FUNC_NAME = re.compile(r"\bfunc\s+(\w+)\s*(?:<[^(]*>)?\s*\(")
INIT_NAME = re.compile(r"\b(init)\b[?!]?\s*(?:<[^(]*>)?\s*\(")
FUNC_TAIL = re.compile(
    r"\s*(?:async\b\s*)?(?:(?:re)?throws\b\s*(?:\([^)]*\)\s*)?)?(?:->\s*(?P<ret>(?:(?!\b(?:func|var|let|init|case)\b)[^{}])*?)\s*)?\{")


def _closing(code: str, start: int, pair: str) -> int:
    """The offset of the bracket closing the one at `start`, or the end."""
    depth = 0
    for i in range(start, len(code)):
        if code[i] == pair[0]:
            depth += 1
        elif code[i] == pair[1]:
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def _parameters(text: str) -> list[tuple[str, str]]:
    """(internal name, type) of each parameter in a parameter list."""
    parts, depth, last = [], 0, 0
    for i, ch in enumerate(text):
        if ch in "([{<":
            depth += 1
        elif ch in ")]}" or (ch == ">" and text[i - 1] != "-"):
            depth -= 1
        elif ch == "," and depth == 0:
            parts.append(text[last:i])
            last = i + 1
    parts.append(text[last:])
    found = []
    for part in parts:
        names, _, kind = part.partition(":")
        if names.split():
            found.append((names.split()[-1], kind.split("=")[0].strip()))
    return found


def swift_functions(code: str, declared: re.Pattern = FUNC_NAME):
    """(name, parameters, return type, body, body offset) of each function with a body in
    `code` (from `_code_only`), signatures over several lines included. With
    INIT_NAME, the same of each initialiser."""
    for m in declared.finditer(code):
        close = _closing(code, m.end() - 1, "()")
        tail = FUNC_TAIL.match(code, close + 1)
        if tail:
            returns = re.split(r"\bwhere\b", tail.group("ret") or "")[0].strip()
            start = tail.end() - 1
            yield m.group(1), _parameters(code[m.end():close]), returns, code[start:_closing(code, start, "{}") + 1], start


def _keeps_its_stop(body: str, original: str, floors: set[str]) -> bool:
    returned = re.findall(r"\breturn\b\s*([^\n]*(?:\n\s*[^\n]*)?)", body)
    held = rf"VerdictFloor\.hold\(\s*{original}\b"
    if re.search(held, body) and all(re.match(rf"{held}|{original}\s*(?:$|[\n}}])", r) for r in returned):
        return True
    is_allow = rf"(?:case\s+\.allow\s*=\s*{original}(?:\.outcome)?\.decision|{original}(?:\.outcome)?\.decision\s*==\s*\.allow)"
    if re.match(rf"\{{\s*guard\s+{is_allow}\s+else\s*\{{\s*return\s+{original}\s*\}}", body):
        return True
    # Hands it on: blank nested braces, then one answer, from a floor.
    flat, depth = "", 0
    for ch in body:
        depth -= ch == "}"
        flat += ch if depth <= 1 else " "
        depth += ch == "{"
    known = {original}

    def hands_on(call: re.Match) -> bool:
        """`floor(…, original, …)`: a floor's name, a known result as a whole argument."""
        arguments = flat[call.end():_closing(flat, call.end() - 1, "()")]
        return call.group("floor") in floors and any(
            re.search(rf"(?:^|[,:])\s*{name}\s*(?:,|$)", arguments) for name in known)

    for m in re.finditer(r"\blet\s+(?P<name>\w+)\s*=\s*(?P<floor>\w+)\(", flat):
        if hands_on(m):
            known.add(m.group("name"))
    returns = flat.count("return ")
    answer = re.search(r"\breturn\s+(?P<floor>\w+)\(", flat) if returns else re.match(r"\{\s*(?P<floor>\w+)\(", flat)
    return returns <= 1 and answer is not None and hands_on(answer)


def check_floor_shape(rebaseline: bool) -> list[str]:
    floors = []
    for module in ("RVEngine", "RVService", "RVHooks", "RVPolicy"):
        for p in swift_files(SOURCES / module):
            for name, parameters, returns, body, _ in swift_functions(
                    _code_only(p.read_text(encoding="utf-8", errors="replace"))):
                originals = [n for n, kind in parameters if kind == "EvaluationResult"]
                if originals and returns == "EvaluationResult" and not name.startswith("proposed"):
                    floors.append((p, name, originals, body))
    names = {name for _, name, _, _ in floors}
    counts: dict[str, int] = {}
    loose: dict[str, list[str]] = {}
    for p, name, originals, body in floors:
        if not any(_keeps_its_stop(body, original, names) for original in originals):
            counts[rel(p)] = counts.get(rel(p), 0) + 1
            loose.setdefault(rel(p), []).append(name)
    errs = ratchet("floor-shape", "EvaluationResult -> EvaluationResult functions that skip VerdictFloor.hold",
                   counts, 0, rebaseline, admit_new=False)
    advice = (" — a function that takes and returns an EvaluationResult must return"
              " VerdictFloor.hold(original, proposed), so it can never loosen a stop: ")
    return [e + advice + ", ".join(loose.get(e.split(":", 1)[0], [])) for e in errs]


# ─── one-test-rng: tests draw from RVTestLaws.SplitMix64 ────────────────────
#
# A failing property or fuzz test prints its seed; the seed only replays if
# every test draws from the same generator. Seven private SplitMix64 copies
# and three copied FuzzMutator files drifted apart once already.

RNG_COPY = re.compile(r"0x9E37_?79B9_?7F4A_?7C15|:\s*RandomNumberGenerator\b|\bmutating\s+func\s+next\(\)\s*->\s*UInt64")
ONE_TEST_RNG_HELP = """
  tests use the shared seeded generator and property kit in Tests/RVTestLaws:
    bad:  struct Seeded: RandomNumberGenerator {
              var state: UInt64
              mutating func next() -> UInt64 { state &+= 0x9E37_79B9_7F4A_7C15; … }
          }
    good: import RVTestLaws
          var random = SplitMix64(seed: 0x5EED)          // or SplitMix64(fnv1aOf: bytes)
          let found = Property.counterexample(gen, seed: 7, shrink: Shrink.array) { holds($0) }
          #expect(found == nil, "\\(found!)")
  Add "RVTestLaws" to the test target's dependencies. Byte fuzzing:
  FuzzMutator / FuzzBudget (Tests/RVTestLaws/Fuzz.swift)."""


def check_one_test_rng(_: bool) -> list[str]:
    errors = []
    for p in swift_files(TESTS):
        if p.relative_to(TESTS).parts[0] == "RVTestLaws":
            continue
        for n, line in enumerate(p.read_text(encoding="utf-8", errors="replace").splitlines(), 1):
            if RNG_COPY.search(code_part(line)):
                errors.append(f"{rel(p)}:{n}: private random generator in a test")
    return errors + [ONE_TEST_RNG_HELP] if errors else []


# ─── stringly-id: ids, sessions, workspaces and digests have types ──────────
#
# A stored `session: String` accepts a workspace path, a request id or "".
# RVDomain has validated newtypes (SessionID, WorkingDirectory, PackID,
# AgentDefinitionID, ContentPayloadDigest, RuntimeSessionID,
# WorkspaceSessionID …). Untrusted raw input (Raw* structs) and wire DTOs
# may stay String; convert at the edge.

STRINGLY_ID = re.compile(
    r"^\s*(?:(?:public|package|internal|private|fileprivate|private\(set\)|public\s+private\(set\))\s+)*"
    r"(?:let|var)\s+(\w*ID|\w*Id|session|workspace|fingerprint|\w*[dD]igest\w*|configDirectory)\s*:\s*String\??\s*(?:$|=|//)"
)
STRINGLY_ID_HELP = """
  a stored id, session, workspace or digest in RVDomain/RVPolicy/RVEngine is a type, not a String:
    bad:  public let definitionID: String?          // anything fits, "" included
    good: public let definitionID: AgentDefinitionID? // validated once, at the edge
          // wire DTO: keep String there and convert with AgentDefinitionID(rawValue:)
  New ids get a RawRepresentable struct in RVDomain with a validating init?(rawValue:)."""


def check_stringly_id(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for module in ("RVDomain", "RVPolicy", "RVEngine"):
        for p in swift_files(SOURCES / module):
            n = sum(1 for line in p.read_text(encoding="utf-8", errors="replace").splitlines()
                    if STRINGLY_ID.search(code_part(line)))
            if n:
                counts[rel(p)] = n
    errs = ratchet("stringly-id", "stored String ids/sessions/workspaces/digests per file (RVDomain, RVPolicy, RVEngine)",
                   counts, 0, rebaseline, admit_new=False)
    return errs + [STRINGLY_ID_HELP] if errs else []


# ─── flag-soup: argv walkers keep their state in one value ──────────────────
#
# A walker with four or more `var x = false` locals lets states exist that
# mean nothing (`expectRegexp && expectFile`), and option-value confusion is
# the bypass class the metamorphic suite keeps finding. Model the grammar
# as data and the pending role as one enum.

BOOL_LOCAL = re.compile(r"^\s*var\s+\w+\s*(?::\s*Bool\s*)?=\s*(?:true|false)\s*$")
FLAG_SOUP_HELP = """
  a function holds 4 or more Bool state flags; keep a walk's state in one value:
    bad:  var expectRegexp = false; var expectFile = false; var afterDoubleDash = false; var skipValues = 0
          for word in words { if skipValues > 0 { … } if expectRegexp { … } if expectFile { … } … }
    good: enum Pending { case none, pattern, file, glob(fold: Bool), skip(count: Int, thenFile: Bool) }
          struct Walk { var pending = Pending.none; mutating func step(_ word: String, spec: ArgvSpec, …) }
          for word in words { walk.step(word, spec: .of(head), into: &scan) }
  Example: GrepArgvSpec / GrepArgvScan in Sources/RVEngine/SecretPathGuard.swift."""


def flag_soup_functions(text: str) -> int:
    found, end = 0, 0
    for _, _, _, body, start in swift_functions(_code_only(text)):
        if start < end:
            continue  # nested: its flags count toward the function around it
        end = start + len(body)
        if sum(1 for line in body.splitlines() if BOOL_LOCAL.match(line)) >= 4:
            found += 1
    return found


def check_flag_soup(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for module in ("RVDomain", "RVEngine", "RVHooks"):
        for p in swift_files(SOURCES / module):
            n = flag_soup_functions(p.read_text(encoding="utf-8", errors="replace"))
            if n:
                counts[rel(p)] = n
    errs = ratchet("flag-soup", "functions with 4+ Bool state locals per file (RVDomain, RVEngine, RVHooks)",
                   counts, 0, rebaseline, admit_new=False)
    return errs + [FLAG_SOUP_HELP] if errs else []


# ─── long-signatures: a decided launch travels as one value ─────────────────
#
# A function with ten or more parameters is retyped at every caller, and its
# optional ones let states exist that mean nothing (a prepared id and an
# accepted id at once). Related facts belong in one type. Counts functions,
# not initialisers: a value's own init lists its fields.

LONG_SIGNATURE = 10
LONG_SIGNATURES_HELP = """
  a function takes 10 or more parameters; group the ones that travel together:
    bad:  func spawn(_ request: …, preparedID: PreparedLaunchID? = nil, acceptedID: PreparedLaunchID? = nil,
                     cwdVerification: …? = nil, timeoutSeconds: UInt64? = nil, …)
    good: func spawn(_ spec: LaunchSpec, context: LaunchContext)
  Example: LaunchSpec in Sources/RVIsolation/LaunchSpec.swift."""


def check_long_signatures(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in (p for m in ISOLATION_MODULES for p in swift_files(SOURCES / m)):
        code = _code_only(p.read_text(encoding="utf-8", errors="replace"))
        n = sum(1 for _, parameters, _, _, _ in swift_functions(code) if len(parameters) >= LONG_SIGNATURE)
        if n:
            counts[rel(p)] = n
    errs = ratchet("long-signatures", "functions with 10+ parameters per file (the isolation modules)",
                   counts, 0, rebaseline, admit_new=False)
    return errs + [LONG_SIGNATURES_HELP] if errs else []


# ─── raw-descriptors: a descriptor closes itself ────────────────────────────
#
# A hand-written close is one more exit path to remember: a guard added above
# it leaks the descriptor, and a second close on the same number can hit a file
# another thread just opened. OwnedDescriptor closes once, when its scope ends.

RAW_CLOSE = re.compile(r"(?<![\w.])(?:(?:Darwin|Foundation|Glibc)\.)?(?:close|closeOwnedSocket)\(\s*[\w($]")
RAW_CLOSE_DECLARATION = re.compile(r"\bfunc\s+$")
RAW_DESCRIPTORS_HELP = """
  a descriptor is closed by hand; let its owner close it:
    bad:  let fd = open(path, O_RDONLY | O_CLOEXEC)
          guard fd >= 0 else { return nil }
          guard fstat(fd, &info) == 0 else { close(fd); return nil }
    good: guard let file = OwnedDescriptor(open(path, O_RDONLY | O_CLOEXEC)),
              fstat(file.raw, &info) == 0
          else { return nil }
  A writer that must know its bytes landed: `guard file.close() else { … }`.
  Example: BoxFileRead.openRegular in Sources/RVIsolation/BoxHomecomingScan.swift."""


def raw_closes(code: str) -> int:
    return sum(1 for m in RAW_CLOSE.finditer(code)
               if not RAW_CLOSE_DECLARATION.search(code[max(0, m.start() - 16):m.start()]))


def check_raw_descriptors(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for module in ISOLATION_MODULES:
        for p in swift_files(SOURCES / module):
            if p.name == "OwnedDescriptor.swift":
                continue
            n = raw_closes(_code_only(p.read_text(encoding="utf-8", errors="replace")))
            if n:
                counts[rel(p)] = n
    errs = ratchet("raw-descriptors", "descriptors closed by hand per file (the isolation modules)",
                   counts, 0, rebaseline, admit_new=False)
    return errs + [RAW_DESCRIPTORS_HELP] if errs else []


# ─── ignored-params: a parameter decides something or is not there ──────────
#
# `_ = image` in a body says the caller's argument does nothing, while the
# signature says it does. The disk-image cancel rules had five, and a retry
# that could never run hid behind one. Counts a name the body uses nowhere
# else. A body with `#if` is left alone: the other platform's branch uses the
# parameter.

IGNORED_PARAMS_HELP = """
  a function throws a parameter away with `_ = name`; remove it, or leave it unnamed when a signature is fixed:
    bad:  func target(image: String, stdout: String) -> String? { _ = image; return device(in: stdout) }
    good: func target(stdout: String) -> String? { device(in: stdout) }
    good: func mayContinue(_: CopyClockPoint) -> Bool { clockAllowsCopy() }"""


# `_ = name` as a whole statement: not `_ = items` with `.map { … }` below it.
IGNORED_NAME = re.compile(r"(?:^|[;{:])[ \t]*_[ \t]*=[ \t]*(\w+)[ \t]*(?=[;}]|\n(?!\s*[.?!&|+*/<>=-])|\Z)", re.M)


def ignored_parameters(code: str) -> int:
    found = 0
    for _, parameters, _, body, _ in swift_functions(code):
        if "#if" not in body:
            names = {name for name, _ in parameters}
            for m in IGNORED_NAME.finditer(body):
                name = m.group(1)
                found += name in names and len(re.findall(rf"\b{name}\b", body)) == 1
    return found


def check_ignored_params() -> list[str]:
    errs = []
    for p in (p for m in ISOLATION_MODULES for p in swift_files(SOURCES / m)):
        n = ignored_parameters(_code_only(p.read_text(encoding="utf-8", errors="replace")))
        if n:
            errs.append(f"{rel(p)}: {n} parameter{'s' if n > 1 else ''} thrown away with `_ = name`")
    return errs + [IGNORED_PARAMS_HELP] if errs else []


# ─── bool-params: a call says what it decided ───────────────────────────────
#
# Three Bools in one signature are eight calls, of which a few make sense, and
# two of them swapped still compile. One enum has only the states that exist.

BOOL_PARAMS = 3
BOOL_PARAMETER = re.compile(r"(?:inout\s+)?Bool\b(?!.*->)")


def function_lines(path: Path, matches) -> list[int]:
    """The line of each function and initialiser in `path` that `matches(parameters, returns)`."""
    code = _code_only(path.read_text(encoding="utf-8", errors="replace"))
    return [_line_of(code, offset) for declared in (FUNC_NAME, INIT_NAME)
            for _, parameters, returns, _, offset in swift_functions(code, declared)
            if matches(parameters, returns)]


def check_bool_params(rebaseline: bool) -> list[str]:
    def matches(parameters, _returns) -> bool:
        return sum(1 for _, kind in parameters if BOOL_PARAMETER.match(kind)) >= BOOL_PARAMS
    return _module_ratchet(
        "bool-params", "functions and inits with 3+ Bool parameters per isolation module (only goes down)",
        _sites(ISOLATION_MODULES, lambda path, _lines: function_lines(path, matches)), rebaseline,
        "name the states in one enum, like DiskHold in Sources/RVIsolation/DiskHold.swift")


# ─── result-returns: a failure passes up on its own ─────────────────────────
#
# A caller of a Result-returning function writes a five-line switch only to
# hand the same error up. `throws(E)` is one `try`, and stays as exhaustive.

def check_result_returns(rebaseline: bool) -> list[str]:
    return _module_ratchet(
        "result-returns", "functions returning Result per isolation module (only goes down)",
        _sites(ISOLATION_MODULES, lambda path, _lines: function_lines(
            path, lambda _parameters, returns: returns.removeprefix("Swift.").startswith("Result<"))), rebaseline,
        f"declare `throws(YourError) -> Value`; {SWIFT_GUIDE}#typed-throws")


# ─── linux-header: CRVLinux names no type of the system's ───────────────────
#
# Its header and Glibc's module both read the system's headers. In a release
# build (one compiler run for a whole module) Swift then takes a type such as
# `timespec` for CRVLinux's, and refuses it in every file that imports only
# Glibc. Debug builds and their tests pass, so nothing else catches it.

LINUX_HEADERS = SOURCES / "CRVLinux" / "include"
LINUX_HEADER_HELP = """
  CRVLinux's header may include only <stddef.h> and <stdint.h>: a system type named there breaks release builds.
    bad:  #include <time.h> … int rv_linux_created(const char *path, struct timespec *time);
    good: int rv_linux_created(const char *path, int64_t *seconds, int64_t *nanoseconds);"""


def check_linux_header(_: bool) -> list[str]:
    errs = []
    for p in sorted(LINUX_HEADERS.glob("*.h")):
        for name in re.findall(r'^[ \t]*#[ \t]*include[ \t]*[<"]([^>"]+)', p.read_text(encoding="utf-8"), re.M):
            if name not in ("stddef.h", "stdint.h"):
                errs.append(f"{rel(p)} includes {name}")
    return errs + [LINUX_HEADER_HELP] if errs else []


# ─── cli-style: the one look (docs/cli-style.md) ─────────────────────────────
#
# Per file and kind; a file not in the baseline must have none. Counts only go
# down: when a screen moves onto Ink, run `--rebaseline` in the same change.

CLI_STYLE_MODULES = ["RVCLI", "RVTUI", "RVPresentation", *ISOLATION_MODULES, "RVMCP"]
CLI_STYLE_KINDS = {
    # "rv: …" / "rv connect: …" / "rv policy ceiling set: …" at the start of
    # a string a person reads; the same with the command interpolated
    # ("rv \(command): …", "rv service \(verb): …"); and "rv pause failed: …" /
    # "rv \(command) failed".
    # "rv \(word)" with no colon or "failed" after it is a name, not a prefix.
    # A sentence that starts with rv ("rv is observing: …", "rv was not
    # paused: …") is not a prefix: its first word is a verb.
    "errors": re.compile(
        r'"rv(?! (?:is|was|needs|wants|paused|protects|would|could|can|did|has|kept|let|stopped)\b)'
        r'(?: [a-z][a-z-]*){0,3}: '
        r'|"rv(?: [a-z][a-z-]*){0,2} \\\([^)"]*\)(?: [a-z][a-z-]*){0,2}: '
        r'|"rv(?: [a-z][a-z-]*){1,3} failed\b'
        r'|"rv(?: [a-z][a-z-]*){0,2} \\\([^)"]*\) failed\b'),
    "next-mark": re.compile(r"→"),
    "escapes": re.compile(r"\\u\{0*1[Bb]\}\["),
    "palette": re.compile(r"\bpalette\.(?:heading|trace|deny|allow|mark|silver|fact|command|muted)\b"),
}
# Where escapes and palette slots belong: the theme and the motion writers.
CLI_STYLE_HOMES = ("Sources/RVTheme/", "Sources/RVCLI/Ink/")


def check_cli_style(rebaseline: bool) -> list[str]:
    counts: dict[str, int] = {}
    for p in swift_files(*(SOURCES / m for m in CLI_STYLE_MODULES)):
        path = rel(p)
        home = path.startswith(CLI_STYLE_HOMES)
        for line in p.read_text(encoding="utf-8", errors="replace").splitlines():
            code = code_part(line)
            if code.lstrip().startswith("///"):
                continue
            for kind, pattern in CLI_STYLE_KINDS.items():
                if home and kind in ("escapes", "palette"):
                    continue
                n = len(pattern.findall(code))
                if n:
                    counts[f"{kind} {path}"] = counts.get(f"{kind} {path}", 0) + n
    errs = ratchet("cli-style", "the one look: rv: prefixes, → marks, raw escapes, palette slots (docs/cli-style.md)",
                   counts, 0, rebaseline, admit_new=False)
    return [e + " — see docs/cli-style.md#" + e.split(" ", 1)[0] for e in errs]


# ─── test-target-modules: a test target tests one module ────────────────────
#
# Only RVCorpusTests may depend on three or more targets. The ones that already
# did are in test-target-modules.txt with the exact names, so they cannot gain
# one. Reads every `let xs: [Target.Dependency] = …` in Package.swift, all
# platforms together. RVTestLaws, the dependency-free test kit, is not counted.

TEST_TARGET_MODULES = BASELINES / "test-target-modules.txt"
DEPENDENCY_LIST = re.compile(r"\blet\s+(\w+)\s*:\s*\[Target\.Dependency\]\s*=")
DEPENDENCY_NAME = re.compile(r"\.product\([^)]*\)|\"([^\"]+)\"")


def _dependency_names(code: str, at: int, lists: dict[str, set[str]]) -> set[str] | None:
    """The names in a dependency expression at `at`: `[…]` literals and list
    variables joined by `+`. None when it is written another way."""
    names: set[str] = set()
    while True:
        at = re.compile(r"\s*").match(code, at).end()
        if code.startswith("[", at):
            end = _closing(code, at, "[]")
            names |= {m[1] for m in DEPENDENCY_NAME.finditer(code, at, end) if m[1]}
            at = end + 1
        elif (word := re.compile(r"\w+").match(code, at)) and word[0] in lists:
            names |= lists[word[0]]
            at = word.end()
        else:
            return None
        plus = re.compile(r"\s*\+").match(code, at)
        if not plus:
            return names
        at = plus.end()


def check_test_target_modules(_: bool) -> list[str]:
    where = rel(TEST_TARGET_MODULES)
    code = "\n".join(c for c, _ in _swift_code_lines((ROOT / "Package.swift").read_text(encoding="utf-8"), blank_strings=False))
    lists: dict[str, set[str]] = {}
    for m in DEPENDENCY_LIST.finditer(code):
        # A `#if` gives one name two lists, and one it cannot read is an error below.
        names = _dependency_names(code, m.end(), lists)
        if names is not None:
            lists[m[1]] = lists.get(m[1], set()) | names
    known: dict[str, set[str]] = {}
    for line in TEST_TARGET_MODULES.read_text().splitlines():
        if line.strip() and not line.startswith("#"):
            target, *names = line.split()
            known[target] = set(names)
    errors = []
    for m in re.finditer(r"\.testTarget\(\s*name:\s*\"([^\"]+)\"\s*,\s*dependencies:", code):
        target, names = m[1], _dependency_names(code, m.end(), lists)
        if names is None:
            errors.append(f"{target}: cannot read its dependencies; use [\"…\"] or a `let xs: [Target.Dependency]` list")
            continue
        names -= {"RVTestLaws"}
        listed = known.pop(target, set())
        if stale := listed - names:
            errors.append(f"{target}: no longer depends on {sorted(stale)} — drop them from {where}")
        elif target != "RVCorpusTests" and len(names) >= 3 and (extra := names - listed):
            errors.append(f"{target}: {len(names)} dependencies, {sorted(extra)} not in {where} — "
                          "test through the module under test, or in its own test target")
    return errors + [f"{where} lists {target}, which Package.swift does not declare" for target in known]


# ─── rules-wired: a check nobody runs checks nothing ─────────────────────────

def check_rules_wired(_: bool) -> list[str]:
    preflight = (ROOT / "Scripts" / "preflight.sh").read_text(encoding="utf-8")
    listed = set(re.findall(r"^  ([\w-]+)$", preflight.partition("ALL_CHECKS=(")[2].partition("\n)")[0], re.M))
    # `name) check_agent_rule rule ;;` runs when ALL_CHECKS has the name; a
    # call inside another check's function always does.
    run = {rule for arm, rule in re.findall(r"^ *(?:([\w-]+)\) *)?check_agent_rule ([\w-]+)", preflight, re.M)
           if not arm or arm in listed}
    return [f"{name}: not run by Scripts/preflight.sh — add it to ALL_CHECKS, run_check and print_list"
            for name in CHECKS if name not in run]


# ─── no-rank-int: verdict and mode order lives in one Comparable ─────────────
#
# allow < ask < deny was once written as five Int rank tables. A new table can
# drift from the others. Compare `TypedRuleVerdict` / `HostMode` values (or map
# to them) and take `max()` for a tighten-only merge.

# An Int-valued computed property or function, or an `[Enum: Int]` table over
# the ordered types. Two of an order's three words are enough: a table may
# leave the third to `default:` or a trailing `return 0`. A body that names
# `.indeterminate` ranks `Decision`, whose order is not one of these.
RANK_INT_HEAD = re.compile(r"\bfunc\s+(?P<func>\w+)|\bvar\s+(?P<var>\w+)\s*:\s*Int\??\s*\{")
RANK_INT_RESULT = re.compile(
    r"\s*(?:async\s+)?(?:throws(?:\s*\([^)]*\))?\s*)?->\s*Int\??\s*(?:where\b[^{]*)?\{")
RANK_INT_TABLE = re.compile(r"\[\s*(?:TypedRuleVerdict|HostMode|MCPToolDecision|ManagedPolicy\.Decision)\s*:\s*Int\??\s*\]")
RANK_INT_LITERAL = re.compile(r"\[(?:[^\[\]:,]*\.\w+\s*:\s*-?\d+\s*(?:,\s*|(?=\]))){2,}\]")
# The two canonical tables, and only as `private var`.
RANK_INT_KEEP = {("Sources/RVDomain/TypedRule.swift", "strictness"), ("Sources/RVDomain/GuardConfig.swift", "oversight")}
VERDICT_WORDS = (("allow", "ask", "deny"), ("off", "observe", "block"))
NO_RANK_INT_HELP = """
  verdict and mode order lives in one Comparable:
    bad:  static func rank(_ v: TypedRuleVerdict) -> Int {
              switch v { case .allow: 0; case .ask: 1; case .deny: 2 }
          }
          matched.max { rank($0) < rank($1) }
    good: rule.verdict > current.verdict      // TypedRuleVerdict: Comparable
          matched.max()                       // tighten-only merge
  A type with the same words maps to TypedRuleVerdict (see
  ManagedPolicy.Decision.verdict) instead of carrying its own table."""


def _braced_body(code: str, open_at: int) -> str:
    """Text from the `{` at open_at to its matching `}`."""
    depth = 0
    for i in range(open_at, len(code)):
        depth += {"{": 1, "}": -1}.get(code[i], 0)
        if depth == 0:
            return code[open_at:i + 1]
    return code[open_at:]


def _after_parameters(code: str, at: int) -> int:
    """Offset past a function's generic clause and parameter list, or -1.
    `->` inside either (a closure parameter) is not a closing `>`."""
    depth = 0
    for i in range(at, len(code)):
        c = code[i]
        if c in "(<[":
            depth += 1
        elif c in ")]" or (c == ">" and code[i - 1] != "-"):
            depth -= 1
            if depth == 0 and c == ")":
                return i + 1
        elif c in "{}":
            return -1
    return -1


def _ranks_words(text: str) -> bool:
    if re.search(r"\.indeterminate\b", text):
        return False
    return any(sum(re.search(rf"\.{w}\b", text) is not None for w in words) >= 2 for words in VERDICT_WORDS)


def rank_int_sites(code: str, path: str = "") -> list[tuple[int, str]]:
    """(line, what) for each Int rank table in comment- and string-free code."""
    out = [(_line_of(code, m.start()), "Int table over an ordered verdict/mode type")
           for m in RANK_INT_TABLE.finditer(code)]
    out += [(_line_of(code, m.start()), "Int table over verdict or mode words")
            for m in RANK_INT_LITERAL.finditer(code) if _ranks_words(m.group())]
    for m in RANK_INT_HEAD.finditer(code):
        name = m.group("func") or m.group("var")
        open_at = m.end() - 1
        if m.group("func"):
            after = _after_parameters(code, m.end())
            result = RANK_INT_RESULT.match(code, after) if after >= 0 else None
            if result is None:
                continue
            open_at = result.end() - 1
        line_start = code.rfind("\n", 0, m.start()) + 1
        if (path, name) in RANK_INT_KEEP and re.match(r"\s*private\s+var\b", code[line_start:m.start() + 3]):
            continue
        if _ranks_words(_braced_body(code, open_at)):
            out.append((_line_of(code, m.start()), f"{name} ranks verdicts or modes as Int"))
    return out


# What the check must and must not flag; run on every use, before Sources.
RANK_INT_BAD = (
    "static func rank(_ v: TypedRuleVerdict) -> Int { switch v { case .allow: 0; case .ask: 1; case .deny: 2 } }",
    "func rank(_ v: TypedRuleVerdict) -> Int { switch v { case .deny: 2; case .ask: 1; default: 0 } }",
    "func rank(_ v: TypedRuleVerdict) -> Int { if v == .deny { return 2 }; if v == .ask { return 1 }; return 0 }",
    "func rank(\n    _ v: HostMode\n) throws(Bad) -> Int? {\n    switch v { case .block: 2; case .observe: 1; default: 0 }\n}",
    "func rank<V: Verdict>(_ v: V) -> Int where V: Sendable { switch v.word { case .allow: 0; default: v == .deny ? 2 : 1 } }",
    "func rank(_ v: Rule, by word: (Rule) -> TypedRuleVerdict) -> Int { switch word(v) { case .deny: 2; case .ask: 1; default: 0 } }",
    "var rank: Int { switch self { case .off: 0; case .observe: 1; default: 2 } }",
    "let ranks: [TypedRuleVerdict: Int] = table",
    "let ranks = [TypedRuleVerdict.allow: 0, .ask: 1, .deny: 2]",
)
RANK_INT_GOOD = (
    "func strength(_ r: EvaluationResult) -> Int { switch r.decision { case .allow: 0; case .deny: 1; case .indeterminate: 2 } }",
    "func denied(_ rules: [TypedRule]) -> Int { rules.count { $0.verdict == .deny } }",
    "func merged(_ v: [TypedRuleVerdict]) -> TypedRuleVerdict { v.max() ?? .deny }",
    "func count(_ body: () -> Void) { body() }\nfunc pick(_ n: Int) -> TypedRuleVerdict { n > 0 ? .deny : .allow }",
)


def check_no_rank_int(_: bool) -> list[str]:
    errors = [f"self-test: not flagged: {s}" for s in RANK_INT_BAD if not rank_int_sites(s)]
    errors += [f"self-test: wrongly flagged: {s}" for s in RANK_INT_GOOD if rank_int_sites(s)]
    if errors:
        return errors
    for p in swift_files(SOURCES):
        code = _code_only(p.read_text(encoding="utf-8", errors="replace"))
        errors += [f"{rel(p)}:{line}: {what}" for line, what in rank_int_sites(code, rel(p))]
    if errors:
        errors.append(NO_RANK_INT_HELP)
    return errors


# ─── error-description: an error's text is its description ───────────────────
#
# `"\(error)"` prints the case name (`commandExecutableMustBeAbsolute`) unless
# the error is CustomStringConvertible. An Error type that already has a text
# property (message, reason, …) must conform, so interpolation, logs and
# agents all reach the same text.

ERROR_DECL = re.compile(r"(?<![\w.])(?:struct|enum|class|actor)\s+(\w+)\s*(?:<[^>{]*>)?\s*:\s*([^{]*)\{")
ERROR_TEXT_PROP = re.compile(
    r"^\s*(?:@\w+\s+)*(?:(?:public|package|internal|fileprivate|nonisolated)\s+)*"
    r"var\s+(message|reason|summary|detail|text|explanation|line)\s*:\s*String\s*\{",
    re.M)
ERROR_DESCRIPTION_HELP = """
  an Error with a text property conforms to CustomStringConvertible:
    bad:  enum OpenCodeLaunchError: Error {
              var message: String { ... }      // "\\(error)" prints the case name
          }
    good: enum OpenCodeLaunchError: Error, CustomStringConvertible {
              var description: String { message }
              var message: String { ... }
          }
  description is diagnostic text: payloads in it are raw unless you quote
  them (`x.debugDescription`). Text for a person or a log line still goes
  through RVPresentation / DisplayedText."""


def check_error_description(_: bool) -> list[str]:
    errors = []
    # `extension X: CustomStringConvertible` counts in the same file, or in
    # any file when X names one error type only (12 types are `Refusal`).
    sources = {p: _code_only(p.read_text(encoding="utf-8", errors="replace")) for p in swift_files(SOURCES)}
    declared: dict[str, int] = {}
    for code in sources.values():
        for m in ERROR_DECL.finditer(code):
            declared[m.group(1)] = declared.get(m.group(1), 0) + 1
    described_anywhere = {m.group(1) for code in sources.values()
                          for m in re.finditer(r"extension\s+((?:\w+\.)*\w+)\b[^{]*CustomStringConvertible", code)}
    for p, code in sources.items():
        described_here = {m.group(1).split(".")[-1] for m in
                          re.finditer(r"extension\s+((?:\w+\.)*\w+)\b[^{]*CustomStringConvertible", code)}
        for m in ERROR_DECL.finditer(code):
            name, inherits = m.group(1), [c.strip() for c in m.group(2).split(",")]
            if not {"Error", "Swift.Error", "LocalizedError"} & set(inherits) or "CustomStringConvertible" in inherits:
                continue
            if name in described_here or (declared.get(name) == 1 and any(
                    d.split(".")[-1] == name for d in described_anywhere)):
                continue
            body = _braced_body(code, m.end() - 1)
            extensions = "".join(_braced_body(code, e.end() - 1)
                                 for e in re.finditer(rf"extension\s+(?:\w+\.)*{name}\b[^{{]*\{{", code))
            # Computed text properties only: a stored `let message` already
            # prints quoted in the default dump (`T(message: "…")`).
            if (prop := ERROR_TEXT_PROP.search(body + extensions)):
                line = code.count("\n", 0, m.start()) + 1
                errors.append(f"{rel(p)}:{line}: {name} has `{prop.group(1)}` but is not CustomStringConvertible")
    if errors:
        errors.append(ERROR_DESCRIPTION_HELP)
    return errors


# ─── owner-check-spi: only an owner check makes an OwnerApproval ─────────────
# `OwnerApproval` is the owner's yes to a gate change. Its initializer is
# behind `@_spi(OwnerCheck)`, so the files that name it are the owner checks.

OWNER_CHECK_FILES = {
    "Sources/RVCLI/CLIOwnerAuth.swift",
    "Sources/RVCLI/Commands/MCPSigningApproval.swift",
    "Sources/RVCLI/DaemonDownOwnerConfirmation.swift",
    "Sources/RVCLI/OwnerConfirmation.swift",
    "Sources/RVService/LoosenProposals.swift",
    "Sources/RVService/ServiceRuntime.swift",
    "Sources/RVService/UnlockReviewCeremony.swift",
}
OWNER_CHECK_DECLARED = "Sources/RVHistory/ChangeAuthority.swift"
# The attribute alone: its import may sit on another line.
OWNER_CHECK_SPI = re.compile(r"@_spi\s*\([^)]*\bOwnerCheck\b")
OWNER_CHECK_HELP = """
  only a file that asks the owner may import `@_spi(OwnerCheck)`:
    bad:  try store.saveMachine(.normal, by: .owner(OwnerApproval(checked: "owner")))
    good: let approval = try await OwnerConfirmation.require("turn safety down")
          try store.saveMachine(.normal, by: .owner(approval))
  a new owner check goes in OWNER_CHECK_FILES (Scripts/agent-rules.py)."""


def check_owner_check_spi(_: bool) -> list[str]:
    importing = {rel(p) for p in swift_files(SOURCES)
                 if OWNER_CHECK_SPI.search(p.read_text(encoding="utf-8", errors="replace"))} - {OWNER_CHECK_DECLARED}
    errors = [f"{f}: can make an OwnerApproval, but is not in OWNER_CHECK_FILES"
              for f in sorted(importing - OWNER_CHECK_FILES)]
    errors += [f"{f}: in OWNER_CHECK_FILES, but does not import @_spi(OwnerCheck); drop the row"
               for f in sorted(OWNER_CHECK_FILES - importing)]
    if errors:
        errors.append(OWNER_CHECK_HELP)
    return errors


# ─── command-shapes: a command on a shape leaves the doing to its runner ─────
# A `ReadCommand` returns what to print and a `GateCommand` the change to make.
# Swift can't stop one from printing, asking or writing on its own, so a file
# that declares or extends one may not name what does those things.

SHAPES_DIR = "Sources/RVCLI/Shapes/"
SHAPE_PROTOCOLS = {"ReadCommand", "GateCommand"}
SHAPE_DECL = re.compile(r"\b(struct|class|enum|protocol|extension)\s+([\w.]+)\s*(?::([^{]*))?\{")
SHAPE_REFUSED = [
    (re.compile(r"\bCommandContext\b|\bprint\s*\(|\bFileHandle\s*\.\s*standard"), "prints or ends the process itself"),
    (re.compile(r"\bOwnerConfirmation\b|\bCLIOwnerAuth\b|\bUserPresence\b"), "asks the owner itself"),
    (re.compile(r"\bLoosenRoute\b|\bServiceClient\b"), "reaches rvd itself"),
    (re.compile(r"\bCLIProcess\b|\bProcessInfo\b"), "looks past its World"),
    (re.compile(r"\bby\s*:\s*\.|\bChangeAuthority\s*\."), "makes its own ChangeAuthority"),
    (re.compile(r"\bfunc\s+run\s*\("), "has its own run()"),
]
COMMAND_SHAPES_HELP = """
  a command on a shape returns a value and its runner does the rest:
    bad:  func step(in world: World) throws(Stop) -> GateStep {
              CommandContext.writeStdout("strict"); try store.saveMachine(.strict, by: .tightening("…")) }
    good: return .make(GateChange(summary: "set safety to strict", asks: .owner) { authority in
              try store.saveMachine(.strict, by: authority); return Reply("strict\\n") })
  what every command needs goes in Sources/RVCLI/Shapes/."""


def check_command_shapes(_: bool) -> list[str]:
    sources = {rel(p): _code_only(p.read_text(encoding="utf-8", errors="replace"))
               for p in swift_files(SOURCES / "RVCLI")}
    declared = [(f, m.group(1), m.group(2).split(".")[-1], set(re.findall(r"\w+", m.group(3) or "")))
                for f, code in sources.items() for m in SHAPE_DECL.finditer(code)]
    shapes = set(SHAPE_PROTOCOLS)
    while (more := {name for _, kind, name, over in declared if kind == "protocol" and over & shapes} - shapes):
        shapes |= more
    commands = {name for _, _, name, over in declared if over & shapes} | shapes
    files = sorted({f for f, _, name, _ in declared if name in commands and not f.startswith(SHAPES_DIR)})
    errors = [f"{f}:{sources[f].count(chr(10), 0, m.start()) + 1}: {why} (`{m.group(0).strip()}`)"
              for f in files for refused, why in SHAPE_REFUSED for m in refused.finditer(sources[f])]
    if not files:
        errors.append("no file outside Shapes/ declares a ReadCommand or GateCommand; did the protocols move?")
    if errors:
        errors.append(COMMAND_SHAPES_HELP)
    return errors


CHECKS = {
    "file-lines": check_file_lines,
    "unsafe-concurrency": check_unsafe_concurrency,
    "module-layers": check_module_layers,
    "core-imports": check_core_imports,
    "no-run-output": check_no_run_output,
    "core-purity": check_core_purity,
    "clock-injected": check_clock_injected,
    "hook-wire": check_hook_wire,
    "corpus-landmines-full": check_corpus_landmines,
    "agent-text-refs": check_agent_text_refs,
    "allow-sites": check_allow_sites,
    "unsafe-total": check_unsafe_total,
    "test-force-unwrap": check_test_force_unwrap,
    "disabled-tests": check_disabled_tests,
    "silent-skips": check_silent_skips,
    "concurrency-style": check_concurrency_style,
    "unsafe-kept": check_unsafe_kept,
    "untyped-json": check_untyped_json,
    "one-json-type": check_one_json_type,
    "typed-throws": check_typed_throws,
    "swallowed-errors": check_swallowed_errors,
    "engine-regex": check_engine_regex,
    "verdict-default": check_verdict_default,
    "modern-idioms": check_modern_idioms,
    "memory-safety": check_memory_safety,
    "comparable-law": check_comparable_law,
    "lock-body-length": check_lock_body_length,
    "rule-name-sniff": check_rule_name_sniff,
    "floor-shape": check_floor_shape,
    "one-test-rng": check_one_test_rng,
    "stringly-id": check_stringly_id,
    "flag-soup": check_flag_soup,
    "long-signatures": check_long_signatures,
    "raw-descriptors": check_raw_descriptors,
    "ignored-params": lambda _rebaseline: check_ignored_params(),
    "bool-params": check_bool_params,
    "result-returns": check_result_returns,
    "linux-header": check_linux_header,
    "cli-style": check_cli_style,
    "test-target-modules": check_test_target_modules,
    "rules-wired": check_rules_wired,
    "no-rank-int": check_no_rank_int,
    "error-description": check_error_description,
    "owner-check-spi": check_owner_check_spi,
    "command-shapes": check_command_shapes,
}


def main(argv: list[str]) -> int:
    if not argv or argv[0] in ("-h", "--help", "--list"):
        print("checks: " + " ".join(CHECKS))
        return 0
    names = list(CHECKS) if argv[0] == "all" else [argv[0]]
    rebaseline = "--rebaseline" in argv
    failed = 0
    for name in names:
        if name not in CHECKS:
            print(f"unknown check {name}", file=sys.stderr)
            return 2
        errors = CHECKS[name](rebaseline)
        if rebaseline:
            errors = CHECKS[name](False)  # what the new baseline still does not admit
        if errors is None:  # a check that forgot its `return` must not read as a pass
            errors = ["the check returned nothing; it must return a list of violations"]
        if errors:
            failed = 1
            print(f"✗ {name} ({len(errors)})")
            for e in errors[:40]:
                print(f"    {e}")
            if len(errors) > 40:
                print(f"    … {len(errors) - 40} more")
        else:
            print(f"✓ {name}")
    return failed


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
