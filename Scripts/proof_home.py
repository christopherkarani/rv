"""A throwaway home with rv installed in it, for the proofs in Scripts/ (VERIFY.md).

`ProofHome` lays out a debug build the way install.sh does (the C front door
as `rv`, the CLI beside it as `rv-cli`, then rvd and the local evaluator),
starts that rvd on a socket of its own and gives a proof the few things it
does with it: ask rv about a command as an agent's hook would, run rv, and
answer rv at a terminal. Nothing outside the folder it makes is touched.

Linux only: rvd's socket lives under XDG_RUNTIME_DIR. On a Mac rvd belongs
to launchd, one per login, so a proof there would meet the owner's own rv.
One at a time as one user, and with no rvd of your own running: setup and
doctor count every rvd the user has.
"""
from __future__ import annotations

import json
import os
import pty
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
C_SOURCES = ("json_escape.c", "json_reply.c", "daemon_trust.c", "hook_fallback.c",
             "observe_gate.c", "local_eval.c", "rvd_state.c", "rv.c")
ANSI = re.compile(r"\x1b\[[0-9;?]*[a-zA-Z]|\x1b\][^\x07]*\x07|\r")


class Checks:
    """Prints one JSON line a check, the way VERIFY.md asks, and keeps score."""

    def __init__(self) -> None:
        self.failed = 0
        self.count = 0

    def __call__(self, name: str, ok: bool, **evidence) -> bool:
        self.count += 1
        record = {"check": name, "status": "PASS" if ok else "FAIL"}
        if not ok:
            self.failed += 1
            record.update({key: value for key, value in evidence.items() if value not in (None, "")})
        print(json.dumps(record, sort_keys=True, default=str), flush=True)
        return ok

    def leaves_out(self, name: str) -> None:
        """A check this proof can't make; its ledger row says why under `allowed_gaps`."""
        print(json.dumps({"check": name, "status": "NOT-TESTED"}), flush=True)

    def finish(self) -> int:
        print(json.dumps({"checks": self.count, "failed": self.failed}), flush=True)
        return 1 if self.failed or self.count == 0 else 0


class ProofHome:
    def __init__(self, bin_dir: str, path: tuple = ()) -> None:
        if sys.platform != "linux":
            raise SystemExit("this proof runs on Linux only (see Scripts/proof_home.py)")
        self.root = tempfile.mkdtemp(prefix="rv-proof-", dir="/tmp")
        self.home = os.path.join(self.root, "home")
        self.bin = os.path.join(self.home, ".local", "bin")
        self.project = os.path.join(self.home, "project")
        runtime = os.path.join(self.root, "run")
        for folder in (self.home, runtime, self.bin, self.project):
            os.makedirs(folder, mode=0o700, exist_ok=True)
        self.socket = os.path.join(runtime, "rv", "evaluate.sock")
        self.env = {
            "HOME": self.home, "XDG_RUNTIME_DIR": runtime, "LANG": "C.UTF-8", "TERM": "dumb",
            "PATH": os.pathsep.join([self.bin, *path, "/usr/bin", "/bin"]), "SHELL": "/bin/bash",
            "GIT_AUTHOR_NAME": "proof", "GIT_AUTHOR_EMAIL": "proof@localhost",
            "GIT_COMMITTER_NAME": "proof", "GIT_COMMITTER_EMAIL": "proof@localhost",
        }
        self.rvd = None
        # OpenClaw loads no plugin from a folder that everyone may write to.
        os.umask(0o022)
        # A proof that is told to stop still cleans up (`finally: close()`).
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
        self._install(os.path.abspath(bin_dir))

    def _install(self, bin_dir: str) -> None:
        source = os.path.join(ROOT, "Sources", "rv-c")
        compiler = shutil.which("clang") or "cc"
        subprocess.run([compiler, "-Os", "-std=c11", "-Wall", "-I", source, "-o", os.path.join(self.bin, "rv"),
                        *(os.path.join(source, name) for name in C_SOURCES)], check=True)
        for built, name in (("rv", "rv-cli"), ("rvd", "rvd"), ("rv-hook-local", "rv-hook-local")):
            path = os.path.join(bin_dir, built)
            if not os.access(path, os.X_OK):
                raise SystemExit("not built: %s (swift build --product %s)" % (path, built))
            shutil.copy2(path, os.path.join(self.bin, name))
        for name in os.listdir(bin_dir):
            if name.endswith((".resources", ".bundle")):
                shutil.copytree(os.path.join(bin_dir, name), os.path.join(self.bin, name), dirs_exist_ok=True)

    # rvd

    @staticmethod
    def running_rvds() -> list:
        """The process ids of every rvd this user runs."""
        found = []
        for name in filter(str.isdigit, os.listdir("/proc")):
            head, _, rest = ProofHome.read("/proc/%s/stat" % name).rpartition(")")
            if head.endswith("(rvd") and rest.split()[0] not in "ZX" and os.stat("/proc/" + name).st_uid == os.getuid():
                found.append(int(name))
        return found

    def start_rvd(self) -> None:
        if self.running_rvds():
            raise SystemExit("an rvd of yours already runs (process %s); stop it first" % self.running_rvds())
        log = open(os.path.join(self.root, "rvd.log"), "ab")
        self.rvd = subprocess.Popen([os.path.join(self.bin, "rvd"), "--idle-exit-seconds", "900"], cwd=self.home,
                                    env=self.env, stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
        log.close()
        end = time.monotonic() + 30
        while not os.path.exists(self.socket):
            if self.rvd.poll() is not None or time.monotonic() > end:
                raise SystemExit("rvd did not start:\n" + self.read(os.path.join(self.root, "rvd.log"))[-2000:])
            time.sleep(0.05)

    def stop_rvd(self) -> None:
        if self.rvd is None:
            return
        if self.rvd.poll() is None:
            self.rvd.send_signal(signal.SIGTERM)
            try:
                self.rvd.wait(10)
            except subprocess.TimeoutExpired:
                self.rvd.kill()
                self.rvd.wait()
        self.rvd = None

    def close(self) -> None:
        self.stop_rvd()
        if os.environ.get("RV_PROOF_KEEP") == "1":
            print("kept " + self.root, file=sys.stderr)
        else:
            shutil.rmtree(self.root, ignore_errors=True)

    # Files

    def path(self, relative: str) -> str:
        return os.path.join(self.home, relative)

    def write(self, relative: str, text: str) -> str:
        path = self.path(relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    @staticmethod
    def read(path: str) -> str:
        try:
            with open(path, encoding="utf-8", errors="replace") as handle:
                return handle.read()
        except OSError:
            return ""

    def files(self, folder: str) -> dict:
        """Every file below `folder` and what it holds, git's own left out."""
        found = {}
        for where, folders, names in os.walk(folder):
            folders[:] = [name for name in folders if name != ".git"]
            for name in (name for name in names if name != ".git"):
                path = os.path.join(where, name)
                found[os.path.relpath(path, folder)] = self.read(path)
        return found

    def make_project(self, files: dict) -> None:
        for relative, text in files.items():
            self.write(os.path.join("project", relative), text)
        for command in ("git init -q -b main", "git add -A", "git commit -q -m first", "git checkout -q -b feature"):
            self.run(command.split(), check=True)

    # Running things

    def run(self, argv: list, cwd: str = "", timeout: float = 60, check: bool = False, **env):
        done = subprocess.run(argv, cwd=cwd or self.project, env=dict(self.env, **env), stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, errors="replace", timeout=timeout)
        if check and done.returncode != 0:
            raise SystemExit("%s failed: %s" % (" ".join(argv), done.stderr.strip()[-500:]))
        return done

    def rv(self, *args, **options):
        return self.run([os.path.join(self.bin, "rv"), *args], **options)

    def ask(self, command: str, host: str = "claude") -> str:
        """rv's answer to an agent's hook call: "allow", or what it says when it stops the command."""
        body = json.dumps({"session_id": "proof", "cwd": self.project, "permission_mode": "default",
                           "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": command},
                           "tool_use_id": "proof"})
        done = subprocess.run([os.path.join(self.bin, "rv"), "hook", "--host", host], input=body, cwd=self.project,
                              env=self.env, capture_output=True, text=True, timeout=30)
        if done.returncode == 0 and done.stdout.strip() == "":
            return "allow"
        return "stopped: " + (done.stdout + done.stderr).strip()

    def rv_at_a_terminal(self, *args, answer: str = "y\n", asked: str = r"\[y/N\]", timeout: float = 30):
        """rv as a person runs it: on a terminal, typing `answer` when it asks. (exit code, what it printed)"""
        pid, terminal = pty.fork()
        if pid == 0:
            os.chdir(self.project)
            os.execve(os.path.join(self.bin, "rv"), ["rv", *args], dict(self.env, TERM="xterm", COLUMNS="100", LINES="40"))
        shown, answered, end = "", False, time.monotonic() + timeout
        while time.monotonic() < end:
            if select.select([terminal], [], [], 0.2)[0]:
                try:
                    chunk = os.read(terminal, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                shown += chunk.decode("utf-8", "replace")
            elif not answered and re.search(asked, ANSI.sub("", shown)):
                os.write(terminal, answer.encode())
                answered = True
        else:
            os.kill(pid, signal.SIGKILL)
        os.close(terminal)
        code = os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1])
        return code, ANSI.sub("", shown).strip()
