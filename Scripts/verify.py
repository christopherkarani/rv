#!/usr/bin/env python3
"""Scripts/verify.py: run the feature ledger's proofs against a real rv build.

The ledger (verify/ledger.json) maps each behaviour rv promises to the script
that proves it by driving the built binary the way a user would. See
VERIFY.md for the rules this enforces.

  Scripts/verify.py list                 every row, its proof, where it runs
  Scripts/verify.py check                validate the ledger, that every Sources module
                                         is in a row or listed as unledgered, and that
                                         the CI job a row names really runs its proof
  Scripts/verify.py self-test            check the CI-claim reader on small workflows
  Scripts/verify.py run BOX-01 STOP-01   run those rows' proofs
  Scripts/verify.py run --changed        run the rows whose paths this branch touches

Run options:
  --bin DIR        build products to prove (default .build/debug)
  --out DIR        where transcripts go (default verify/out/<timestamp>)
  --base REF       what --changed diffs against (default origin/main)
  --platform P     linux | macos | mac-local (default: this machine)
  --summary FILE   append a Markdown summary (CI passes $GITHUB_STEP_SUMMARY)

Results, per row:
  PROVED        the proof exited 0 and reported no FAIL, GAP, SKIP or NOT-TESTED
  FAILED        anything else. A skipped or not-tested check is a failure
                unless the row lists it under "allowed_gaps" with a reason.
  CANT-VERIFY   the row needs a platform this machine is not (e.g. a real
                Apple silicon Mac); it names what it needs.
  UNPROVED      the row has no proof yet. It is a promise nobody has proved.

Exit status: 0 when every requested row is PROVED; 1 when one FAILED;
3 when none failed but one could not be verified here or has no proof,
or (--changed) when a module listed as an unledgered gap changed.
Stdlib only, Python 3.8+, so it runs on any CI image and on a stock Mac.
"""
from __future__ import annotations

import argparse
import datetime
import fnmatch
import json
import os
import platform
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LEDGER = ROOT / "verify" / "ledger.json"
WORKFLOWS = ROOT / ".github" / "workflows"
PLATFORMS = ("linux", "macos", "mac-local")
TIERS = ("T0", "T1", "T2", "T3")
OK_STATUSES = {"PASS", "BENCH", "INFO"}
NEVER_OK = {"FAIL", "ERROR"}
PROBE_PREFIX = "RV_PROBE_RESULT="
PLAIN_SKIP = re.compile(r"^\s*(SKIP|SKIPPED|NOT-TESTED)\b")


def load_ledger(path: Path = LEDGER) -> list:
    return load_data(path)["rows"]


def load_data(path: Path = LEDGER) -> dict:
    with path.open() as handle:
        return json.load(handle)


UNLEDGERED_KINDS = ("gap", "test-only")


def source_modules() -> list:
    sources = ROOT / "Sources"
    return sorted(p.name for p in sources.iterdir() if p.is_dir())


def module_rows(rows: list, module: str) -> list:
    """Rows whose paths match at least one file in Sources/<module>."""
    files = [rel(p) for p in (ROOT / "Sources" / module).rglob("*") if p.is_file()]
    return [row["id"] for row in rows
            if any(fnmatch.fnmatch(name, pattern) for pattern in row.get("paths", []) for name in files)]


def check_coverage(data: dict) -> list:
    """Every Sources module is claimed by a row or listed as unledgered with a reason."""
    rows, unledgered = data["rows"], data.get("unledgered", {})
    problems = []
    for module in source_modules():
        covered = module_rows(rows, module)
        entry = unledgered.get(module)
        if covered and entry:
            problems.append("unledgered.%s: rows %s now cover it; drop the entry" % (module, ", ".join(covered)))
        elif not covered and not entry:
            problems.append("Sources/%s: no row's paths match it. Add it to the row whose proof drives it, "
                            "or list it under 'unledgered' with kind (%s) and why" % (module, " | ".join(UNLEDGERED_KINDS)))
        elif entry and (entry.get("kind") not in UNLEDGERED_KINDS or not entry.get("why")):
            problems.append("unledgered.%s: needs kind (%s) and why" % (module, " | ".join(UNLEDGERED_KINDS)))
    for module in sorted(set(unledgered) - set(source_modules())):
        problems.append("unledgered.%s: no such Sources module" % module)
    return problems


def unledgered_touched(data: dict, files: list) -> list:
    """(module, entry) for changed files in modules no row proves."""
    out = []
    for module, entry in sorted(data.get("unledgered", {}).items()):
        if any(name.startswith("Sources/%s/" % module) for name in files):
            out.append((module, entry))
    return out


def check_ledger(rows: list) -> list:
    problems = []
    seen = set()
    required = ("id", "promise", "artifact", "tier", "paths")
    for index, row in enumerate(rows):
        where = row.get("id", "row %d" % index)
        for key in required:
            if key not in row:
                problems.append("%s: missing %r" % (where, key))
        if where in seen:
            problems.append("%s: duplicate id" % where)
        seen.add(where)
        if not re.fullmatch(r"[A-Z]+-\d{2}", str(row.get("id", ""))):
            problems.append("%s: id must look like BOX-01" % where)
        if row.get("tier") not in TIERS:
            problems.append("%s: tier must be one of %s" % (where, ", ".join(TIERS)))
        proof = row.get("proof")
        if proof is None:
            if not row.get("unproved_because"):
                problems.append("%s: no proof, so say why in 'unproved_because'" % where)
            continue
        if not isinstance(proof.get("run"), list) or not proof["run"]:
            problems.append("%s: proof.run must be a non-empty argv list" % where)
            continue
        script = next((part for part in proof["run"] if str(part).startswith("Scripts/")), None)
        for path in (script, proof.get("ci_script")):
            if path and not (ROOT / path).exists():
                problems.append("%s: %s does not exist" % (where, path))
        bad = [p for p in proof.get("platforms", []) if p not in PLATFORMS]
        if not proof.get("platforms") or bad:
            problems.append("%s: proof.platforms must be from %s" % (where, ", ".join(PLATFORMS)))
        for gap in row.get("allowed_gaps", []):
            if not gap.get("check") or not gap.get("why"):
                problems.append("%s: each allowed_gaps entry needs 'check' and 'why'" % where)
    return problems


# ─── CI claims: does the job a row names really run its proof? ───────────────

# Ways a job stays green although the proof never ran, or ran and failed. A
# step skipped by its runner or by a repo variable is how BOX-01 went unproved
# from 2026-12-12 while its row still named the job.
HOLLOW = (
    (re.compile(r"\brunner\."), "depends on which runner it gets"),
    (re.compile(r"\bvars\."), "depends on a repo variable"),
)


def yaml_lines(text: str) -> list:
    """The lines that mean something: no blanks, no whole-line comments."""
    return [line for line in text.split("\n") if line.strip() and not line.lstrip().startswith("#")]


def indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def yaml_child(lines: list, key: str) -> list:
    """The `key:` line at the top level of `lines` and everything under it."""
    top = min((indent(line) for line in lines), default=0)
    for start, line in enumerate(lines):
        if indent(line) == top and re.match(r"%s:(\s|$)" % re.escape(key), line.strip()):
            end = start + 1
            # A list may sit at its key's own indent.
            while end < len(lines) and (indent(lines[end]) > top or lines[end].lstrip().startswith("- ")):
                end += 1
            return lines[start:end]
    return []


def yaml_items(lines: list) -> list:
    """The items of a block list, each as mapping lines with its dash blanked."""
    items = []
    top = min((indent(line) for line in lines), default=0)
    for line in lines:
        if indent(line) == top and line.lstrip().startswith("- "):
            items.append([])
            line = line.replace("- ", "  ", 1)
        if items:
            items[-1].append(line)
    return items


def yaml_scalar(lines: list, key: str) -> str:
    return " ".join(line.strip() for line in yaml_child(lines, key))[len(key) + 1:].strip()


MATRIX_VALUE = re.compile(r"\$\{\{ *matrix\.([\w-]+) *\}\}")


def job_named(workflow: list, name: str) -> tuple:
    """The body of the job with this `name:` (or id), or nothing, and the matrix
    value in its name (`swift test (cli)` of `swift test (${{ matrix.shard }})`).
    For an item under `include:`, the body has that item's values filled in."""
    jobs = yaml_child(workflow, "jobs")[1:]
    top = min((indent(line) for line in jobs), default=0)
    for line in jobs:
        if indent(line) == top:
            key = line.strip().rstrip(":")
            body = yaml_child(jobs, key)[1:]
            title = yaml_scalar(body, "name").strip("'\"")
            if name in (key, title):
                return body, ""
            parts = MATRIX_VALUE.split(title)
            if len(parts) != 3 or not (name.startswith(parts[0]) and name.endswith(parts[2])):
                continue
            value = name[len(parts[0]):len(name) - len(parts[2])]
            matrix = yaml_child(yaml_child(body, "strategy")[1:], "matrix")[1:]
            for item in yaml_items(yaml_child(matrix, "include")[1:]):
                if yaml_scalar(item, parts[1]).strip("'\"") == value:
                    return [MATRIX_VALUE.sub(lambda use: yaml_scalar(item, use[1]).strip("'\""), line) for line in body], value
            if re.search(r"[\"' ]%s\b" % re.escape(value), yaml_scalar(body, "strategy")):
                return body, value
    return [], ""


def covers(entry: str, path: str) -> bool:
    """Whether a workflow's `paths:` entry starts it for all of a row's path.
    Either may hold `*` (any name) and `**` (any depth, which only `**` takes)."""
    wanted = "".join({"**": ".*", "*": "[^/\n]*"}.get(part, re.escape(part)) for part in re.split(r"(\*\*|\*)", entry))
    return re.fullmatch(wanted, path.replace("**", "\n"), re.S) is not None


def ci_claim_problems(row: dict, workflow_text) -> list:
    """Why the CI job in `proof.ci` ("workflow / job") doesn't prove this row.

    `workflow_text` maps a workflow's file name, without `.yml`, to its text, or None.
    """
    proof = row["proof"]
    claim = proof["ci"]
    file, _, job_name = claim.partition(" / ")
    text = workflow_text(file)
    if text is None:
        return ["ci %r: no .github/workflows/%s.yml" % (claim, file)]
    workflow = yaml_lines(text)
    job, value = job_named(workflow, job_name)
    if not job:
        return ["ci %r: %s.yml has no job named %r" % (claim, file, job_name)]
    script = proof.get("ci_script") or next((part for part in proof["run"] if str(part).startswith("Scripts/")), None)
    wanted = re.compile(r"(?<![\w-])(%s)(?![\w.-])" % "|".join(re.escape(w) for w in (row["id"], script) if w))
    steps = [step for step in yaml_items(yaml_child(job, "steps")[1:]) if wanted.search(yaml_scalar(step, "run"))]
    if not steps:
        return ["ci %r: no step there runs %s or %s" % (claim, row["id"], script)]

    problems = []

    def hollow(part: list) -> list:
        condition = yaml_scalar(part, "if")
        why = [reason for pattern, reason in HOLLOW if pattern.search(condition)]
        if value and "matrix." in condition and "'%s'" % value not in condition:
            why.append("is skipped for %r" % value)
        return why + (["may fail and stay green (continue-on-error)"] if yaml_scalar(part, "continue-on-error") not in ("", "false") else [])

    for reason in hollow(job):
        problems.append("ci %r: the job %s" % (claim, reason))
    # One step that always runs the proof is enough.
    if all(hollow(step) for step in steps):
        problems.append("ci %r: the step that runs the proof %s" % (claim, " and ".join(hollow(steps[0]))))
    trigger = yaml_child(yaml_child(workflow, "on")[1:], "pull_request")[1:]
    listed = [line.strip()[2:].strip("'\"") for line in yaml_child(trigger, "paths")[1:]]
    missing = [path for path in row.get("paths", []) if listed and not any(covers(entry, path) for entry in listed)]
    if missing:
        problems.append("ci %r: %s.yml doesn't start for %s, which the row covers" % (claim, file, ", ".join(missing)))
    return problems


def check_ci_claims(rows: list) -> list:
    def text(name: str):
        path = WORKFLOWS / (name + ".yml")
        return path.read_text() if path.is_file() else None

    return ["%s: %s" % (row["id"], problem) for row in rows if (row.get("proof") or {}).get("ci")
            for problem in ci_claim_problems(row, text)]


def self_test() -> int:
    workflow = """
on:
  pull_request:
    paths:
      - "Sources/A/**"
      - "Sources/C/Box*.swift"
jobs:
  first:
    name: other job
    steps:
      - run: Scripts/a-proof.py
  second:
    name: the job
    runs-on: macos-26
    steps:
      - uses: actions/checkout@v4
      # - run: Scripts/commented-proof.py
      - name: Proofs (NAMED-01)
        if: ${{ !cancelled() }}
        run: |
          python3 Scripts/a-proof.py --fast
          python3 Scripts/verify.py run LIST-01 LIST-02
      - name: Only some runners
        if: ${{ !cancelled() && runner.environment == 'github-hosted' }}
        run: Scripts/runner-proof.py
      - run: Scripts/soft-proof.py
        continue-on-error: true
  third:
    name: switched job
    if: vars.ON == '1'
    steps:
      - run: Scripts/a-proof.py
  fourth:
    name: split (${{ matrix.part }})
    strategy:
      matrix:
        part: ${{ fromJSON(github.event_name == 'pull_request' && '["one","two"]' || '["all"]') }}
    steps:
      - if: ${{ matrix.part == 'one' || matrix.part == 'all' }}
        run: Scripts/a-proof.py
  fifth:
    name: ${{ matrix.name }}
    strategy:
      matrix:
        include:
          - name: with one box (x86)
            script: Scripts/a-proof.py
          - name: with all boxes (x86)
            script: Scripts/all-proofs.sh
    steps:
      - run: ${{ matrix.script }}
"""
    failures = 0

    def expect(what: str, want, script="Scripts/a-proof.py", ci="w / the job", row="ROW-01", paths=("Sources/A/**",), **proof) -> None:
        nonlocal failures
        got = ci_claim_problems({"id": row, "paths": list(paths), "proof": {"run": ["python3", script], "ci": ci, **proof}},
                                {"w": workflow}.get)
        if (want is None and got) or (want is not None and not any(want in problem for problem in got)):
            print("verify self-test: %s: got %r, want %r" % (what, got, want), file=sys.stderr)
            failures += 1

    expect("runs by script", None)
    expect("runs by row id", None, script="Scripts/x.py", row="LIST-02")
    expect("by job id", None, ci="w / second")
    expect("no such workflow", "no .github/workflows/gone.yml", ci="gone / the job")
    expect("no such job", "has no job named", ci="w / release")
    expect("another job's step", "no step there runs", script="Scripts/x.py")
    expect("only in a step's name", "no step there runs", script="Scripts/x.py", row="NAMED-01")
    expect("only in a comment", "no step there runs", script="Scripts/commented-proof.py")
    expect("a longer script name", "no step there runs", script="Scripts/a-proof")
    expect("runner condition", "the step that runs the proof depends on which runner", script="Scripts/runner-proof.py")
    expect("continue-on-error", "may fail and stay green", script="Scripts/soft-proof.py")
    expect("job behind a variable", "the job depends on a repo variable", ci="w / switched job")
    expect("the part that runs it", None, ci="w / split (one)")
    expect("a part that skips it", "is skipped for 'two'", ci="w / split (two)")
    expect("no such part", "has no job named", ci="w / split (three)")
    expect("a named item's script", None, ci="w / with one box (x86)")
    expect("another item's script", "no step there runs", ci="w / with all boxes (x86)")
    expect("the script CI runs it by", None, ci="w / with all boxes (x86)", ci_script="Scripts/all-proofs.sh")
    expect("path filter", "doesn't start for Sources/B/**", paths=("Sources/A/**", "Sources/B/**"))
    expect("path filter, inside a listed folder", None, paths=("Sources/A/a.swift", "Sources/A/deep/**"))
    expect("path filter, beside a listed folder", "doesn't start for Sources/AB/a.swift", paths=("Sources/AB/a.swift",))
    expect("path filter, by file name", None, paths=("Sources/C/Box.swift", "Sources/C/BoxVM*.swift"))
    expect("path filter, one folder down", "doesn't start for Sources/C/Box/a.swift, Sources/C/**",
           paths=("Sources/C/Box/a.swift", "Sources/C/**"))
    print("verify self-test: %s" % ("%d failed" % failures if failures else "ok"))
    return 1 if failures else 0


def this_platform() -> str:
    if sys.platform == "darwin":
        # A real Mac (not a hosted runner) is opted in explicitly.
        return "mac-local" if os.environ.get("RV_VERIFY_MAC_LOCAL") == "1" else "macos"
    return "linux"


def runnable_here(proof: dict, here: str) -> bool:
    platforms = proof.get("platforms", [])
    if here in platforms:
        return True
    # A real Mac can run everything a hosted Mac runs.
    return here == "mac-local" and "macos" in platforms


def changed_files(base: str) -> list:
    names = set()
    for args in (["git", "diff", "--name-only", base + "...HEAD"], ["git", "diff", "--name-only", "HEAD"],
                 ["git", "ls-files", "--others", "--exclude-standard"]):
        result = subprocess.run(args, cwd=ROOT, capture_output=True, text=True)
        if result.returncode != 0:
            sys.exit("verify: %s failed: %s" % (" ".join(args), result.stderr.strip()))
        names.update(line for line in result.stdout.splitlines() if line)
    return sorted(names)


def touched_rows(rows: list, files: list) -> list:
    picked = []
    for row in rows:
        if any(fnmatch.fnmatch(name, pattern) for name in files for pattern in row["paths"]):
            picked.append(row)
    return picked


def rel(path: Path) -> str:
    try:
        return str(path.relative_to(ROOT))
    except ValueError:
        return str(path)


def expand(argv: list, values: dict) -> list:
    expanded = []
    for part in argv:
        part = str(part)
        for key, value in values.items():
            part = part.replace("{%s}" % key, value)
        expanded.append(part)
    return expanded


def judge_output(text: str, row: dict) -> list:
    """Return the problems in a proof's output: failed, skipped or untested checks."""
    allowed = {gap["check"] for gap in row.get("allowed_gaps", [])}
    problems = []
    for line in text.splitlines():
        record = None
        stripped = line.strip()
        if stripped.startswith(PROBE_PREFIX):
            stripped = stripped[len(PROBE_PREFIX):]
        if stripped.startswith("{") and '"status"' in stripped:
            try:
                record = json.loads(stripped)
            except ValueError:
                record = None
        if isinstance(record, dict) and "status" in record:
            status = str(record["status"]).upper()
            check = str(record.get("check") or record.get("name") or "?")
            if status in OK_STATUSES:
                continue
            if status == "KNOWN-GAP" and (record.get("tracked") or check in allowed):
                continue
            if status in NEVER_OK or check not in allowed:
                problems.append("%s %s" % (status, check))
            continue
        if PLAIN_SKIP.match(line) and not any(name in line for name in allowed):
            problems.append(line.strip()[:120])
    return problems


def run_row(row: dict, here: str, values: dict, out: Path) -> dict:
    proof = row.get("proof")
    if proof is None:
        return {"id": row["id"], "result": "UNPROVED", "detail": row["unproved_because"]}
    if not runnable_here(proof, here):
        need = " or ".join(proof["platforms"])
        return {"id": row["id"], "result": "CANT-VERIFY", "detail": "needs %s (this is %s)" % (need, here)}
    argv = expand(proof["run"], values)
    extra = {key: str(value) for key, value in (proof.get("env") or {}).items()}
    if proof.get("root") and os.geteuid() != 0:
        argv = ["sudo", "env", "PATH=" + os.environ.get("PATH", "")] + ["%s=%s" % item for item in extra.items()] + argv
        extra = {}
    transcript = out / ("%s.txt" % row["id"])
    started = time.monotonic()
    header = "$ %s\n# row %s: %s\n# %s on %s\n\n" % (
        " ".join(argv), row["id"], row["promise"],
        datetime.datetime.now().astimezone().isoformat(timespec="seconds"), platform.platform())
    try:
        # A proof has its own time limit, so it must not spend it in the build queue.
        env = {**os.environ, "RV_BUILD_SLOTS": "0", **extra}
        result = subprocess.run(argv, cwd=ROOT, capture_output=True, text=True, env=env,
                                timeout=proof.get("timeout", 900), stdin=subprocess.DEVNULL)
        text, code = result.stdout + result.stderr, result.returncode
    except subprocess.TimeoutExpired as error:
        text = (error.stdout or b"").decode(errors="replace") if isinstance(error.stdout, bytes) else (error.stdout or "")
        text += "\n# verify: timed out after %ss\n" % proof.get("timeout", 900)
        code = "timeout"
    except OSError as error:
        text, code = "# verify: could not start: %s\n" % error, "no-start"
    seconds = round(time.monotonic() - started, 1)
    transcript.write_text(header + text + "\n# exit %s after %ss\n" % (code, seconds))
    problems = judge_output(text, row)
    if code != 0:
        problems.insert(0, "exit %s" % code)
    gaps = text.count('"status": "KNOWN-GAP"') + text.count('"status":"KNOWN-GAP"')
    detail = "; ".join(problems[:6])
    if not problems and gaps:
        detail = "%d known gap%s (tracked), see transcript" % (gaps, "" if gaps == 1 else "s")
    return {"id": row["id"], "result": "FAILED" if problems else "PROVED",
            "detail": detail, "seconds": seconds, "known_gaps": gaps,
            "transcript": rel(transcript)}


MARK = {"PROVED": "✓", "FAILED": "✗", "CANT-VERIFY": "?", "UNPROVED": "○"}


def summarize(results: list, here: str) -> str:
    lines = ["### Proofs (%s)" % here, "", "| Row | Result | Detail |", "|---|---|---|"]
    for item in results:
        detail = item.get("detail", "").replace("|", "\\|")
        if item.get("transcript"):
            detail = (detail + " " if detail else "") + "`%s`" % item["transcript"]
        lines.append("| %s | %s %s | %s |" % (item["id"], MARK[item["result"]], item["result"], detail))
    return "\n".join(lines) + "\n"


def command_list(rows: list, as_json: bool) -> int:
    if as_json:
        print(json.dumps(rows, indent=2))
        return 0
    for row in rows:
        proof = row.get("proof")
        where = ", ".join(proof["platforms"]) if proof else "no proof"
        ci = (proof or {}).get("ci") or ("not in CI" if proof else "")
        print("%-9s %s  %s" % (row["id"], row["tier"], row["promise"]))
        print("          %s | %s%s" % (where, ci, "" if proof else " | " + row["unproved_because"]))
    unproved = sum(1 for row in rows if not row.get("proof"))
    outside_ci = sum(1 for row in rows if row.get("proof") and not row["proof"].get("ci"))
    print("\n%d rows: %d unproved, %d proved only by hand (not in CI)" % (len(rows), unproved, outside_ci))
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    listing = sub.add_parser("list")
    listing.add_argument("--json", action="store_true")
    sub.add_parser("check")
    sub.add_parser("self-test")
    run = sub.add_parser("run")
    run.add_argument("ids", nargs="*")
    run.add_argument("--changed", action="store_true")
    run.add_argument("--base", default="origin/main")
    run.add_argument("--bin", default=str(ROOT / ".build" / "debug"))
    run.add_argument("--out")
    run.add_argument("--platform", choices=PLATFORMS)
    run.add_argument("--summary")
    args = parser.parse_args(argv)

    if args.command == "self-test":
        return self_test()
    data = load_data()
    rows = data["rows"]
    if args.command == "list":
        return command_list(rows, args.json)
    if args.command == "check":
        problems = check_ledger(rows) + check_coverage(data)
        # The claims read rows check_ledger already found well formed.
        problems = problems or check_ci_claims(rows)
        for problem in problems:
            print("verify/ledger.json: " + problem, file=sys.stderr)
        if not problems:
            gaps = sum(1 for e in data.get("unledgered", {}).values() if e.get("kind") == "gap")
            print("verify/ledger.json: %d rows ok; %d Sources modules have no proof row (unledgered gap)" % (len(rows), gaps))
        return 1 if problems else 0

    problems = check_ledger(rows)
    if problems:
        sys.exit("verify: fix the ledger first:\n  " + "\n  ".join(problems))
    by_id = {row["id"]: row for row in rows}
    unknown = [name for name in args.ids if name not in by_id]
    if unknown:
        sys.exit("verify: no such row: %s (see Scripts/verify.py list)" % ", ".join(unknown))
    picked = [by_id[name] for name in args.ids]
    unproved_changes = []
    if args.changed:
        files = changed_files(args.base)
        picked += [row for row in touched_rows(rows, files) if row not in picked]
        for module, entry in unledgered_touched(data, files):
            print("verify: Sources/%s changed and no row proves it (%s: %s)" % (module, entry["kind"], entry["why"]))
            if entry["kind"] == "gap":
                unproved_changes.append(module)
    if not picked:
        if unproved_changes:
            # Not a pass: shipped code changed and nothing here can prove it.
            print("verify: nothing to run, and %s changed with no proof row (exit 3)" % ", ".join(unproved_changes))
            return 3
        print("verify: no rows requested or touched; nothing to prove")
        return 0

    here = args.platform or this_platform()
    stamp = datetime.datetime.now().strftime("%Y-%m-%dT%H%M%S")
    out = Path(args.out or ROOT / "verify" / "out" / stamp).resolve()
    out.mkdir(parents=True, exist_ok=True)
    bin_dir = str(Path(args.bin).resolve())
    values = {"bin": bin_dir, "rv": os.path.join(bin_dir, "rv"), "out": str(out), "root": str(ROOT)}

    results = []
    for row in picked:
        print("▸ %s  %s" % (row["id"], row["promise"]), flush=True)
        item = run_row(row, here, values, out)
        results.append(item)
        print("  %s %s%s" % (MARK[item["result"]], item["result"],
                             "  " + item["detail"] if item.get("detail") else ""), flush=True)
    (out / "results.json").write_text(json.dumps({"platform": here, "results": results}, indent=2) + "\n")
    text = summarize(results, here)
    if args.summary:
        with open(args.summary, "a") as handle:
            handle.write(text)
    counts = {key: sum(1 for item in results if item["result"] == key) for key in MARK}
    print("\n%(PROVED)d proved · %(FAILED)d failed · %(CANT-VERIFY)d can't verify here · %(UNPROVED)d unproved" % counts)
    print("transcripts → %s" % out)
    if counts["FAILED"]:
        return 1
    if unproved_changes:
        print("also changed with no proof row: %s" % ", ".join(unproved_changes))
    return 3 if counts["CANT-VERIFY"] or counts["UNPROVED"] or unproved_changes else 0


if __name__ == "__main__":
    sys.exit(main())
