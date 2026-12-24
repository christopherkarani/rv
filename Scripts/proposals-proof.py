#!/usr/bin/env python3
"""Scripts/proposals-proof.py: a filed proposal reaches the owner (PROP-01).

Starts a throwaway rvd with its own HOME, as Scripts/never-stop-proof.py
does, and runs the built rv against it over rvd's real socket:
- an agent (no terminal) asks for an exception: rv files it, changes nothing;
- `rv proposals` lists it and `rv proposals p-1` shows it, each a new process
  on a new connection;
- approving or declining it without a terminal is refused, and it still waits;
- with rvd stopped, `rv proposals` says rvd is not reachable.
With RV_PROOF_PASSWORD set to the login password of the account this runs as,
it also approves one proposal and declines another at a terminal of its own,
a wrong password first each time. Use a
throwaway account in a container: rvd asks PAM about the real one.

Linux only (rvd's Unix socket under XDG_RUNTIME_DIR).

One JSON line per check: {"check": ..., "status": PASS|FAIL|SKIP, ...}.
Exit 0 when no check failed, 1 otherwise.

Usage: Scripts/proposals-proof.py [BIN-DIR]   (default .build/debug)
"""
from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import pty
import select
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REASON = "rebasing the release branch"
FAILED: list[str] = []


def load_replay():
    spec = importlib.util.spec_from_file_location("hook_replay", os.path.join(ROOT, "Scripts", "hook-replay.py"))
    module = importlib.util.module_from_spec(spec)
    sys.modules["hook_replay"] = module
    spec.loader.exec_module(module)
    return module


def check(name: str, ok: bool, said: str) -> None:
    line = {"check": name, "status": "PASS" if ok else "FAIL"}
    if not ok:
        line["said"] = said[-600:]
        FAILED.append(name)
    print(json.dumps(line, ensure_ascii=False), flush=True)


class Proof:
    def __init__(self, rv: str, daemon):
        self.rv, self.daemon = rv, daemon
        self.allowlist = os.path.join(daemon.home, ".config", "rv", "allowlist.toml")

    def run(self, *args: str, agent: bool = False) -> tuple[int, str]:
        env = dict(self.daemon.env, **({"CLAUDECODE": "1"} if agent else {}))
        done = subprocess.run([self.rv, *args], cwd=self.daemon.cwd, env=env, stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=30)
        return done.returncode, done.stdout + done.stderr

    def at_terminal(self, *args: str, password: str) -> tuple[int, str]:
        """`rv` with a terminal of its own, typing `password` when asked."""
        pid, terminal = pty.fork()
        if pid == 0:
            os.chdir(self.daemon.cwd)
            os.execve(self.rv, [self.rv, *args], self.daemon.env)
        said, typed, deadline = b"", False, time.monotonic() + 40
        while time.monotonic() < deadline:
            if not select.select([terminal], [], [], 0.2)[0]:
                continue
            try:
                chunk = os.read(terminal, 4096)
            except OSError:  # the terminal closed: rv ended
                break
            if not chunk:
                break
            said += chunk
            if not typed and b"Password for" in said and said.rstrip().endswith(b":"):
                time.sleep(0.2)  # echo is off once the prompt is read
                os.write(terminal, password.encode() + b"\n")
                typed = True
        else:
            os.kill(pid, 9)
        status = os.waitpid(pid, 0)[1]
        os.close(terminal)
        return os.waitstatus_to_exitcode(status), said.decode("utf-8", "replace")

    def unchanged(self) -> bool:
        return not os.path.exists(self.allowlist)

    def agent_asks(self) -> None:
        code, said = self.run("allowlist", "add", "core.git:reset-hard", "--reason", REASON, agent=True)
        check("an agent's exception is filed as p-1 and changes nothing",
              code == 0 and "as proposal p-1" in said and self.unchanged(), f"exit {code}: {said}")

    def owner_reads(self) -> None:
        for args in (["proposals"], ["proposals", "p-1"]):
            code, said = self.run(*args)
            check(f"rv {' '.join(args)} shows it, with its reason",
                  code == 0 and "p-1" in said and "core.git:reset-hard" in said and REASON in said, f"exit {code}: {said}")

    def nobody_at_a_terminal(self) -> None:
        for verb in ("approve", "reject"):
            code, said = self.run("proposals", verb, "p-1", agent=True)
            waits = "p-1" in self.run("proposals")[1]
            check(f"rv proposals {verb} p-1 without a terminal is refused, and p-1 still waits",
                  code == 77 and waits and self.unchanged(), f"exit {code}: {said}")

    def owner_approves(self) -> None:
        password = os.environ.get("RV_PROOF_PASSWORD")
        name = "the owner approves p-1 and declines p-2 at a terminal with the login password"
        if not password:
            print(json.dumps({"check": name, "status": "SKIP", "why": "RV_PROOF_PASSWORD is not set"}), flush=True)
            return
        code, said = self.at_terminal("proposals", "approve", "p-1", password=password + "x")
        check("a wrong password approves nothing", code == 77 and self.unchanged(), f"exit {code}: {said}")
        code, said = self.at_terminal("proposals", "approve", "p-1", password=password)
        held = "" if self.unchanged() else pathlib.Path(self.allowlist).read_text(encoding="utf-8")
        approved = code == 0 and "Approved p-1" in said and "core.git:reset-hard" in held
        filed = self.run("allowlist", "add", "core.git:clean-force", "--reason", REASON, agent=True)[1]
        code, wrong = self.at_terminal("proposals", "reject", "p-2", password=password + "x")
        check("a wrong password declines nothing, and rv says so",
              code == 77 and "Wrong password" in wrong and "p-2" in self.run("proposals")[1], f"exit {code}: {filed}{wrong}")
        code, declined = self.at_terminal("proposals", "reject", "p-2", password=password)
        check(name, approved and code == 0 and "Declined p-2" in declined and "p-2" not in self.run("proposals")[1],
              f"exit {code}: {said}{declined}")

    def rvd_down(self) -> None:
        self.daemon.stop()
        code, said = self.run("proposals")
        check("with rvd stopped, rv proposals says it is not reachable",
              code != 0 and "rvd is not reachable" in said, f"exit {code}: {said}")


def main() -> int:
    if not sys.platform.startswith("linux"):
        print("proposals-proof.py runs on Linux only", file=sys.stderr)
        return 1
    bin_dir = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, ".build", "debug"))
    workdir = tempfile.mkdtemp(prefix="rv-prop-", dir="/tmp")
    try:
        daemon = load_replay().Daemon(os.path.join(bin_dir, "rvd"), workdir)
        try:
            proof = Proof(os.path.join(bin_dir, "rv"), daemon)
            proof.agent_asks()
            proof.owner_reads()
            proof.nobody_at_a_terminal()
            proof.owner_approves()
            proof.rvd_down()
        finally:
            daemon.kill()
    finally:
        shutil.rmtree(workdir, ignore_errors=True)
    return 1 if FAILED else 0


if __name__ == "__main__":
    sys.exit(main())
