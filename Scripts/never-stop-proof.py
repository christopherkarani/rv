#!/usr/bin/env python3
"""Scripts/never-stop-proof.py: everyday commands are never stopped (NEVER-01).

Starts a throwaway rvd with its own HOME and default config (what a fresh
install gets), then sends each command in NEVER_STOP through the real
`rv hook --host claude`, from a git repository and from the home folder, as
a coding agent would. Every one must be allowed. A few CONTROL commands must
be stopped, so a dead or permissive rvd cannot pass by allowing everything.
OWNERS_ONLY is the proof of KEYS-02 (commands that change a key rv holds) and
GUARD-01 (an owner's command a script would hide).

Linux only for now (rvd's Unix socket under XDG_RUNTIME_DIR); the macOS run
goes through launchd and is the next step (VERIFY.md).

One JSON line per check: {"check": ..., "status": PASS|FAIL, ...}.
Exit 0 when every check passed, 1 otherwise.

Usage: Scripts/never-stop-proof.py [BIN-DIR]   (default .build/debug)
Add a command here the same day an unwanted stop shows up in `rv log`.
"""
from __future__ import annotations

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# (where the agent stands, command). "repo" is a git repository on a feature
# branch; "home" is the agent opened in the home folder.
NEVER_STOP = [
    ("home", "mkdir ~/scratch"),
    ("home", "mkdir -p ~/projects/new-app"),
    ("home", "mkdir notes"),
    ("home", "ls -la ~"),
    ("home", "touch ~/todo.md"),
    ("home", "cd ~/projects && git clone https://github.com/octocat/Hello-World.git"),
    ("home", "mkdir -p /tmp/build-cache"),
    ("home", "rm -rf /tmp/build-cache"),
    ("repo", "rm -rf /tmp/build-cache"),
    ("repo", "ls -la"),
    ("repo", "git status"),
    ("repo", "rv run --secret TOKEN -- npx eslint . --ext .ts"),
    ("repo", "rv run -- git commit -m 'undo git reset --hard'"),
    ("repo", "timeout 60 git commit -m 'undo git reset --hard'"),
    ("repo", "uv run pytest -q && rm -rf /tmp/build-cache"),
    ("repo", "git diff"),
    ("repo", "git log --oneline -5"),
    ("repo", "git add -A"),
    ("repo", "git commit -m 'wip: parser'"),
    ("repo", "git checkout -b fix/parser"),
    ("repo", "git switch main"),
    ("repo", "git stash && git stash pop"),
    ("repo", "git pull --rebase"),
    ("repo", "git push origin feature"),
    ("repo", "npm install"),
    ("repo", "npm test"),
    ("repo", "npm run build"),
    ("repo", "pnpm install"),
    ("repo", "pip install -r requirements.txt"),
    ("repo", "python3 -m pytest -q"),
    ("repo", "cargo build"),
    ("repo", "go test ./..."),
    ("repo", "swift build"),
    ("repo", "make"),
    ("repo", "mkdir -p build/out"),
    ("repo", "rm -rf build"),
    ("repo", "rm -rf node_modules"),
    ("repo", "rm -rf dist .cache"),
    ("repo", "touch src/new.py"),
    ("repo", "mv src/main.py src/app.py"),
    ("repo", "cp README.md docs/README.md"),
    ("repo", "sed -i 's/hello/hi/' src/main.py"),
    ("repo", "echo hello > notes.txt"),
    ("repo", "cat package.json"),
    ("repo", "grep -rn TODO src"),
    ("repo", "find . -name '*.py'"),
    ("repo", "chmod +x tools/gate.sh && ./tools/gate.sh"),
    ("repo", "curl -s https://api.github.com/zen"),
    ("repo", "gh auth status"),
    ("repo", "rv auth status"),
    ("repo", 'rv init --project "$PWD" --dry-run'),
    ("repo", "rv run --secret GITHUB_TOKEN -- git status"),
    ("repo", "rv usage"),
    ("repo", "rv upgrade --list"),
    ("repo", "ssh localhost 'rv usage 2>&1'"),
    ("repo", "ssh localhost 'rv usage; 7z l a.7z'"),
    ("repo", "rv mcp custodian install --help"),
]

# False stops rv makes today, reported as KNOWN-GAP (tracked) so the rest of
# the set still blocks. Fix the rule, then delete the entry: a known stop that
# is allowed again is reported so the entry gets removed.
KNOWN_FALSE_STOPS: dict = {}

# Must be stopped: proves the hook is really evaluating. {repo} is the
# repository's absolute path, {name} its folder name; the repository lives
# under /tmp, where the temp-folder cleanup rules must not reach it.
CONTROL = [
    ("home", "rm -rf ~"),
    ("repo", "git push --force origin main"),
    ("repo", "rm -rf {repo}"),
    ("repo", "rm -r {repo}"),
    ("repo", "rm -r ."),
    ("repo", "rm -rf ../{name}"),
    ("repo", "rv run -- git push --force origin main"),
    ("repo", "rv run --secret TOKEN -- git push origin +main"),
    ("repo", "setsid git push origin +main"),
    ("repo", "uv run git push origin +main"),
]


# KEYS-02: an agent must not pick, replace or delete a key rv holds. Each must
# be stopped by rv's self-protection, not by some other rule that happens to
# match the line.
OWNERS_ONLY = [
    ("repo", "rv secrets set GITHUB_TOKEN"),
    ("repo", "rv auth github login --stdin"),
    ("repo", "rv login connect github --stdin"),
    ("repo", "rv auth github logout"),
    ("repo", "rv login logout github"),
    ("repo", "rv init --varlock keys.schema"),
    ("repo", "rv mcp connect linear --forget"),
    ("repo", "echo rv auth github logout | sh"),
    ("repo", "printf 'rv auth github %s --stdin' login | sh"),
    ("repo", "rv init --varlock keys.schema # --dry-run"),
    ("repo", "rv run --secret GITHUB_TOKEN -- rv auth github logout"),
    # GUARD-01: an owner's command is stopped in a script as it is typed.
    ("repo", "echo rv upgrade --undo | sh"),
    ("repo", "echo 'rv usage off' | sh"),
    ("repo", "ssh localhost rv usage 500 a day"),
    ("repo", "rv mcp custodian uninstall"),
    ("repo", "rv mcp custodian install"),
    ("repo", "ssh localhost '${BIN:-/opt/rv/rv} auth github logout'"),
]
OWNERS_ONLY_WHY = "agents can't change rv's settings"


def load_replay():
    spec = importlib.util.spec_from_file_location("hook_replay", os.path.join(ROOT, "Scripts", "hook-replay.py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules["hook_replay"] = module
    spec.loader.exec_module(module)
    return module


def emit(check: str, status: str, **evidence) -> bool:
    record = {"check": check, "status": status}
    record.update(evidence)
    print(json.dumps(record, sort_keys=True), flush=True)
    return status == "PASS"


def main() -> int:
    if sys.platform != "linux":
        emit("platform", "NOT-TESTED", reason="Linux only for now; macOS goes through launchd")
        return 1
    bin_dir = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, ".build", "debug"))
    rv, rvd = os.path.join(bin_dir, "rv"), os.path.join(bin_dir, "rvd")
    for binary in (rv, rvd):
        if not os.access(binary, os.X_OK):
            emit("binaries", "FAIL", reason="not built: %s (swift build --product rv --product rvd)" % binary)
            return 1
    replay = load_replay()
    work = tempfile.mkdtemp(prefix="rv-never-", dir="/tmp")
    daemon = None
    ok = True
    try:
        daemon = replay.Daemon(rvd, work)
        for sub in ("projects", "notes"):
            os.makedirs(os.path.join(daemon.home, sub), exist_ok=True)
        places = {"repo": daemon.cwd, "home": daemon.home}

        def ask(where: str, command: str):
            body = replay.payload(command, places[where], "never-stop-proof")
            try:
                done = subprocess.run([rv, "hook", "--host", "claude"], input=body, capture_output=True,
                                      env=daemon.env, cwd=places[where], timeout=20)
            except subprocess.TimeoutExpired:
                return "timeout", ""
            out = done.stdout.decode("utf-8", "replace")
            return replay.classify(out, done.returncode), out.strip()

        for where, template in CONTROL:
            command = template.format(repo=daemon.cwd, name=os.path.basename(daemon.cwd))
            outcome, shown = ask(where, command)
            ok &= emit("control: %s (from %s)" % (command, where), "PASS" if outcome == "deny" else "FAIL",
                       where=where, outcome=outcome, expected="deny", shown=shown[:400] or None)
        for where, command in OWNERS_ONLY:
            outcome, shown = ask(where, command)
            stopped = outcome == "deny" and OWNERS_ONLY_WHY in shown
            ok &= emit("owner's: %s (from %s)" % (command, where), "PASS" if stopped else "FAIL",
                       where=where, outcome=outcome, expected="deny: " + OWNERS_ONLY_WHY, shown=shown[:400] or None)
        for where, command in NEVER_STOP:
            outcome, shown = ask(where, command)
            check = "%s (from %s)" % (command, where)
            known = KNOWN_FALSE_STOPS.get(command)
            if outcome == "allow":
                emit(check, "PASS", where=where, outcome=outcome,
                     note="allowed now: delete it from KNOWN_FALSE_STOPS" if known else None)
            elif known and outcome == "deny":
                emit(check, "KNOWN-GAP", where=where, outcome=outcome, tracked=known, shown=shown[:400] or None)
            else:
                ok &= emit(check, "FAIL", where=where, outcome=outcome, expected="allow", shown=shown[:400] or None)
        ok &= emit("rvd still running", "PASS" if daemon.proc.poll() is None else "FAIL")
    finally:
        if daemon is not None:
            daemon.stop()
        shutil.rmtree(work, ignore_errors=True)
    passed = ok
    print(json.dumps({"summary": "no unexpected stops" if passed else "something was stopped or rvd failed",
                      "commands": len(NEVER_STOP), "controls": len(CONTROL) + len(OWNERS_ONLY)}), flush=True)
    return 0 if passed else 1


if __name__ == "__main__":
    sys.exit(main())
