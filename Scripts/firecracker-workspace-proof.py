#!/usr/bin/env python3
"""Use rv's own commands on Linux with a real VM: `rv workspace` from start to close.

Usage: Scripts/firecracker-workspace-proof.py --bin DIR --built DIR [--only WORDS]

--bin holds rv, rv-workspace-host, rv-microvm, rv-isolation-exec and
rv-guest-init.cpio, side by side as rv installs them, from a debug build made
with RV_LINUX_BOX=1 (`LinuxBoxSupport`). --built holds what
image/build-linux.sh wrote. The host needs a usable /dev/kvm and git.

firecracker-box-proof.py is the other half: the VM and what is in it, which
this takes as proved. This one checks what a person sees of it, and what
happens to their project. Same output and exit status.
"""

import argparse
import importlib.util
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("box_proof", Path(__file__).with_name("firecracker-box-proof.py"))
box_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(box_proof)
expect, write, Ended, Terminal = box_proof.expect, box_proof.write, box_proof.Ended, box_proof.Terminal

KEY = "sk-live-abcdefghijklmnopqrstuvwx1234"
CHECKS = []


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof:
    """A home with rv in it, and one project; an empty one, or `home`."""

    def __init__(self, binaries, built, folder, home=None):
        self.bin = folder / "home/.local/bin"
        shutil.copytree(binaries, self.bin)
        self.built = Path(built).resolve()
        self.home = home or folder / "home"
        self.config = self.home / ".config/rv"
        self.root = self.config / "microvm"
        self.project = self.home / (folder.name if home else "") / "app"
        run = folder / "run"
        run.mkdir(mode=0o700)
        self.environment = {"PATH": os.environ["PATH"], "HOME": str(self.home), "XDG_RUNTIME_DIR": str(run)}
        self.make(self.project)
        self.proof = self

    def make(self, project):
        write(project / "src/a", "one\n")
        write(project / "src/b", "two\n")
        write(project / ".env", "API_KEY=%s\n" % KEY, 0o600)
        write(project / ".gitignore", ".env\npipe\n")
        os.mkfifo(project / "pipe")
        for step in (["init", "-q"], ["add", "-A"], ["commit", "-qm", "first"]):
            subprocess.run(
                ["git", "-C", str(project), "-c", "user.name=t", "-c", "user.email=t@example.invalid", *step],
                check=True, env=self.environment)

    def arguments(self, command, options=()):
        """For `Terminal`."""
        return [str(self.bin / "rv"), "workspace", "run", *options, "--", *command]

    def rv(self, *arguments, timeout=120, project=None):
        ended = subprocess.run(
            [str(self.bin / "rv"), *arguments], env=self.environment, cwd=project or self.project,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        return Ended(ended.returncode, ended.stdout, ended.stderr)

    def run(self, script):
        return self.rv("workspace", "run", "--", "/bin/sh", "-c", script)

    def text(self, path):
        try:
            return (self.project / path).read_text()
        except FileNotFoundError:
            return None

    def git(self, *arguments):
        return subprocess.run(
            ["git", "-C", str(self.project), *arguments], env=self.environment, check=True, capture_output=True,
            text=True).stdout

    def hosts(self):
        return [int(line.split()[0]) for line in box_proof.processes(str(self.bin / "rv-workspace-host"))]

    def copies(self):
        return sorted(copy.name.split("-")[0] for copy in self.config.glob("boxes/*/*-*") if copy.is_dir())

    def running(self):
        return box_proof.processes(str(self.bin)) + box_proof.processes(str(self.config))

    def wait_gone(self, seconds=30):
        deadline = time.monotonic() + seconds
        while running := self.running():
            if time.monotonic() > deadline:
                raise AssertionError("still running: %s" % running)
            time.sleep(0.1)


@check("no box is open before the first command, and looking opens none")
def nothing_open(proof):
    ended = subprocess.run(
        [str(proof.bin / "rv-microvm"), "prepare", "--root", str(proof.root), "--image", box_proof.IMAGE, "--load",
         str(proof.built)], env=proof.environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
    expect(ended.returncode, 0, ended.stderr)
    ended = proof.rv("workspace", "status")
    expect((ended.code, ended.out.startswith("no workspace")), (0, True), ended.out + ended.err)
    expect((proof.hosts(), proof.copies()), ([], []))


@check("a command runs in a VM of its own: its output, its exit status, and what rv kept from it")
def first_run(proof):
    before = os.stat(proof.project / "src/a")
    ended = proof.run(
        "pwd; id -un; cat /proc/sys/kernel/random/boot_id; cat src/a src/b; ls -A; cat .env;"
        " echo six > src/a; rm src/b; mkdir new; echo n > new/n; echo err >&2; exit 7")
    lines = ended.out.splitlines()
    # Only what the command said; a command has one terminal for both its outputs.
    expect((ended.code, lines[:2], lines[-1]), (7, [str(proof.project), "rv"], "err"), ended.err)
    expect(lines[2] != Path("/proc/sys/kernel/random/boot_id").read_text().strip(), True, "the kernel is this host's")
    expect(lines[3:5], ["one", "two"])
    expect(("pipe" in lines, KEY in ended.out, "API_KEY=" in ended.out), (False, False, True), ended.out)
    said = [line for line in ended.err.splitlines() if "masked 1 key" in line or '"pipe"' in line or "first start" in line]
    expect(len(said), 3, ended.err)
    # The project is as it was until the box closes.
    after = os.stat(proof.project / "src/a")
    expect((proof.text("src/a"), proof.text("src/b"), proof.text("new/n")), ("one\n", "two\n", None))
    expect((after.st_ino, after.st_mtime_ns), (before.st_ino, before.st_mtime_ns))


@check("the box stays open for the next command, which finds what the last one left")
def second_run(proof):
    ended = proof.rv("workspace", "status")
    expect((ended.code, "phase active" in ended.out, len(proof.hosts())), (0, True, 1), ended.out + ended.err)
    expect(proof.run("cat src/a new/n; ls src").lines(), ["six", "n", "a"])
    # The same length again, within a second or so of the last edit.
    expect(proof.run("echo ten > src/a").code, 0)


@check("a person's terminal: its size, Ctrl-C and the exit status")
def terminal(proof):
    here = os.getcwd()
    os.chdir(proof.project)
    try:
        run = Terminal(proof, ["/bin/bash", "--norc", "-i"])
    finally:
        os.chdir(here)
    run.until("$ ")
    run.type("stty size; cat src/a\r")
    run.until("31 97")
    run.until("ten")
    run.type("sleep 100\r")
    time.sleep(0.5)
    run.type("\x03")
    run.type("echo status-$?\r")
    run.until("status-130")
    run.type("exit 9\r")
    expect(run.end(), 9)


@check("another image, a Mac and a relative program are refused before anything starts")
def refused(proof):
    for options, words in (
        (["--microvm", "alpine:3.20", "--", "/bin/true"], "boots only rv's own image"),
        (["--macvm", "dev", "--", "/bin/true"], "needs a Mac"),
        (["--", "true"], "absolute path"),
    ):
        ended = proof.rv("workspace", "run", *options)
        expect((ended.code, words in ended.err), (64, True), ended.err)


@check("close puts the changes into the project, and nothing of the box is left")
def closes(proof):
    write(proof.project / "mine", "yours\n")
    expect(proof.rv("workspace", "close").code, 0)
    expect((proof.text("src/a"), proof.text("src/b"), proof.text("new/n")), ("ten\n", None, "n\n"))
    expect((proof.text("mine"), proof.text(".env")), ("yours\n", "API_KEY=%s\n" % KEY))
    expect((proof.project / "pipe").is_fifo(), True, "the pipe")
    proof.wait_gone()
    expect(proof.copies(), [])
    ended = proof.rv("workspace", "status")
    expect((ended.code, ended.out.startswith("no workspace")), (0, True), ended.out)


@check("close ends what still runs in the box, and brings home what it wrote")
def closes_running(proof):
    run = subprocess.Popen(
        proof.arguments(["/bin/sh", "-c", "echo later > src/later; echo started; sleep 300; echo woke"]),
        env=proof.environment, cwd=proof.project, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, text=True)
    expect(run.stdout.readline(), "started\n")
    ended = proof.rv("workspace", "close")
    expect(ended.code, 0, ended.err)
    out, _ = run.communicate(timeout=30)
    expect((run.returncode != 0, out), (True, ""), "exit status %d" % run.returncode)
    expect((proof.text("src/later"), proof.copies()), ("later\n", []))
    proof.wait_gone()


@check("a second command beside the first goes on when that one ends, and what it committed comes home as a branch")
def beside(proof):
    def start(script):
        return subprocess.Popen(
            proof.arguments(["/bin/sh", "-c", script]), env=proof.environment, cwd=proof.project,
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    first = start("echo ready; read go; echo one > src/first")
    expect(first.stdout.readline(), "ready\n")
    second = start(
        "echo ready; read go; sleep 2; echo two > src/second; git add -A;"
        " git -c user.name=t -c user.email=t@example.invalid commit -qm second; echo three > src/third; echo done")
    expect(second.stdout.readline(), "ready\n")
    # A box gives a command a terminal, which shows what is typed.
    out, err = first.communicate("go\n", timeout=60)
    expect((first.returncode, out), (0, "go\n"), err)
    out, err = second.communicate("go\n", timeout=60)
    expect((second.returncode, out), (0, "go\ndone\n"), err)
    expect("rv/shell-1" in err, True, err)
    expect(proof.git("show", "rv/shell-1:src/third"), "three\n")
    expect(proof.git("show", "rv/shell-1:src/second"), "two\n")
    expect((proof.rv("workspace", "close").code, proof.text("src/first"), proof.text("src/second")), (0, "one\n", None))
    proof.wait_gone()


@check("a file changed on both sides stops the close, and rv says where the box's work is")
def conflict(proof):
    expect(proof.run("echo box > src/a").code, 0)
    write(proof.project / "src/a", "mine\n")
    ended = proof.rv("workspace", "close")
    expect((ended.code != 0, "src/a changed in the box and in the project" in ended.err), (True, True), ended.err)
    kept = [Path(line.split("the agent's work is kept in ")[1]) for line in ended.err.splitlines() if "is kept in" in line]
    expect(((kept[0] / "src/a").read_text(), proof.text("src/a")), ("box\n", "mine\n"))
    expect(proof.copies(), ["kept"])
    proof.wait_gone()
    # The next box has the project as it is, and none of the kept work.
    expect(proof.run("cat src/a").out, "mine\n")
    expect(proof.rv("workspace", "close").code, 0)
    expect((proof.text("src/a"), proof.copies()), ("mine\n", ["kept"]))
    proof.wait_gone()


@check("a host that is killed loses nothing: its box ends, the project is as it was, and the work is kept")
def killed(proof):
    kept = proof.copies()
    expect(proof.run("echo late > src/late").code, 0)
    for pid in proof.hosts():
        os.kill(pid, signal.SIGKILL)
    proof.wait_gone()
    ended = proof.rv("workspace", "status")
    expect("rv workspace start" in ended.out, True, ended.out + ended.err)
    ended = proof.rv("workspace", "start")
    expect(ended.code, 0, ended.err)
    expect((proof.text("src/late"), proof.copies()), (None, ["copy", *kept, "kept"]))
    ended = proof.rv("workspace", "leftovers")
    found = [Path(line.split()[0]) / "src/late" for line in ended.out.splitlines() if "/kept-" in line]
    expect(sorted(path.read_text() for path in found if path.exists()), ["late\n"], ended.out)
    # The next box has the project's files, and nothing of the lost one's.
    expect(sorted(proof.run("ls -1 src").lines()), sorted(os.listdir(proof.project / "src")))
    expect(proof.rv("workspace", "close").code, 0)
    expect(proof.text("src/late"), None)
    proof.wait_gone()


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", required=True)
    parser.add_argument("--built", required=True)
    parser.add_argument("--only", help="run the checks whose name has these words, and the first")
    options = parser.parse_args()
    folder = Path(tempfile.mkdtemp(prefix="rv-workspace-proof.", dir="/tmp"))
    proof = Proof(options.bin, options.built, folder)
    try:
        return 1 if box_proof.prove(proof, CHECKS, (nothing_open,), options.only) else 0
    finally:
        for line in box_proof.processes(str(folder)):
            os.kill(int(line.split()[0]), signal.SIGKILL)
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
