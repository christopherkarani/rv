#!/usr/bin/env python3
"""Use rv's box commands on Linux with a real VM: `rv box list`, `done`, `close` and `rv undo`.

Usage: Scripts/firecracker-commands-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-workspace-proof.py takes, and goes on from it: that one
proves how a box opens, and this one the ways to end it.

These commands find boxes in the home of the account itself, whatever HOME
says. So this runs in that home, and only when rv has nothing there yet: it
stops with 2 before it touches anything when `~/.config/rv` exists, and
removes what it made at the end.
"""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import pwd
import shutil
import signal
import sys
import tempfile

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "workspace_proof", Path(__file__).with_name("firecracker-workspace-proof.py"))
workspace_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(workspace_proof)
box_proof, expect, write = workspace_proof.box_proof, workspace_proof.expect, workspace_proof.write

CHECKS = []


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof(workspace_proof.Proof):
    """rv in the account's own home, with two projects."""

    def __init__(self, binaries, built, folder, home):
        super().__init__(binaries, built, folder, home)
        self.other = self.project.with_name("other")
        self.make(self.other)
        # What rv shows for a project.
        self.shown = "~/%s" % self.project.relative_to(home)

    def arguments(self, command):
        """For `Terminal`: any command of rv's."""
        return [str(self.bin / "rv"), *command]

    def at_terminal(self, *arguments, folder=None):
        here = os.getcwd()
        os.chdir(folder or self.project)
        try:
            return box_proof.Terminal(self, arguments)
        finally:
            os.chdir(here)

    def doctor(self):
        """What rv doctor finds. It is never well: this account has no rvd."""
        return json.loads(self.rv("doctor", "--json").out)

    def state(self):
        """The files of the project, but for git's own."""
        return {
            str(path.relative_to(self.project)): path.read_text()
            for path in sorted(self.project.rglob("*"))
            if path.is_file() and ".git" not in path.relative_to(self.project).parts}


@check("no box is listed before the first command")
def nothing_open(proof):
    workspace_proof.nothing_open(proof)
    ended = proof.rv("box", "list")
    expect((ended.code, "no boxes" in ended.out), (0, True), ended.out + ended.err)


@check("rv box list, rv and rv status name an open box")
def named(proof):
    expect(proof.run("echo box > src/a; echo new > src/new; rm src/b").code, 0)
    for arguments in (["box", "list"], [], ["status"]):
        ended = proof.rv(*arguments)
        expect(proof.shown in ended.out, True, "rv %s: %s%s" % (" ".join(arguments), ended.out, ended.err))
    found = proof.doctor()
    expect((found["box"]["wall"], found["leftovers"]), ("firecracker", {
        "applicable": True, "sessions": 0, "stranded_images": 0, "unattached_image_files": 0}))


@check("rv box done puts the changes into the project, and ends the box")
def done(proof):
    ended = proof.rv("box", "done")
    expect((ended.code, "changed 3 files" in ended.out), (0, True), ended.out + ended.err)
    expect(proof.state(), {
        ".env": "API_KEY=%s\n" % workspace_proof.KEY, ".gitignore": ".env\npipe\n", "src/a": "box\n", "src/new": "new\n"})
    proof.wait_gone()
    expect((proof.copies(), "no boxes" in proof.rv("box", "list").out), ([], True))


@check("rv undo asks first, and then puts every file back as it was before the box")
def undo(proof):
    landed = proof.state()
    ended = proof.rv("undo")
    expect((ended.code, "landed 3 files" in ended.out + ended.err, proof.state()), (1, True, landed), ended.out + ended.err)
    terminal = proof.at_terminal("undo")
    terminal.until("[Y/n]")
    terminal.type("y\r")
    terminal.until("Put back 3 files")
    expect(terminal.end(), 0)
    expect((proof.text("src/a"), proof.text("src/b"), proof.text("src/new")), ("one\n", "two\n", None))


@check("a commit made in the box is a commit in the project, beside your own edits")
def commits(proof):
    ended = proof.run(
        "echo committed > src/a; git add -A;"
        " git -c user.name=t -c user.email=t@example.invalid commit -qm 'made in the box'; echo later > src/later")
    expect(ended.code, 0, ended.out + ended.err)
    write(proof.project / "src/b", "mine\n")
    ended = proof.rv("box", "done")
    expect(ended.code, 0, ended.out + ended.err)
    expect(proof.git("log", "--format=%s"), "made in the box\nfirst\n")
    expect(proof.git("show", "HEAD:src/a"), "committed\n")
    expect(proof.git("status", "--porcelain"), " M src/b\n?? src/later\n")
    expect((proof.text("src/b"), proof.text("src/later")), ("mine\n", "later\n"))
    proof.git("fsck", "--no-dangling")
    proof.wait_gone()


@check("commits made on both sides are both kept, the box's on a branch beside yours")
def commits_both(proof):
    commit = "git add -A; git -c user.name=t -c user.email=t@example.invalid commit -qm %s"
    expect(proof.run("echo box > src/a; " + commit % "theirs").code, 0)
    write(proof.project / "src/b", "again\n")
    proof.git("add", "-A")
    proof.git("-c", "user.name=t", "-c", "user.email=t@example.invalid", "commit", "-qm", "yours")
    ended = proof.rv("box", "done")
    expect((ended.code, "you changed it too" in ended.out), (0, True), ended.out + ended.err)
    branch = proof.git("branch", "--show-current").strip()
    expect(proof.git("log", "-1", "--format=%s").strip(), "yours")
    expect(proof.git("log", "-1", "--format=%s", branch + ".from-box").strip(), "theirs")
    proof.git("fsck", "--no-dangling")
    proof.wait_gone()


@check("a file you changed too stays yours, with the box's beside it")
def both(proof):
    before = proof.state()
    expect(proof.run("echo theirs > src/a; echo new > src/c").code, 0)
    write(proof.project / "src/a", "yours\n")
    ended = proof.rv("box", "done")
    expect((ended.code, "you changed it too" in ended.out), (0, True), ended.out + ended.err)
    expect(proof.state(), {**before, "src/a": "yours\n", "src/a.from-box": "theirs\n", "src/c": "new\n"})
    proof.wait_gone()


@check("closing a box whose host died keeps its work, and says where")
def cut_off(proof):
    expect(proof.run("echo lost > src/a").code, 0)
    before = proof.state()
    for pid in proof.hosts():
        os.kill(pid, signal.SIGKILL)
    ended = proof.rv("doctor")
    expect(("never finished" in ended.out, "rv box close %s" % proof.shown in ended.out), (True, True), ended.out + ended.err)
    ended = proof.rv("box", "close", ".")
    expect((ended.code, "was cut off, so its work is kept in" in ended.err), (0, True), ended.out + ended.err)
    where = ended.err.split("its work is kept in ")[1].splitlines()[0]
    kept = Path(where.replace("~", str(proof.home), 1))
    expect(((kept / "src/a").read_text(), proof.state()), ("lost\n", before))
    proof.wait_gone()
    expect(proof.doctor()["leftovers"].get("kept_copies"), [where])
    # Tidying up never takes a box's work with it.
    ended = proof.rv("box", "tidy")
    expect((ended.code, (kept / "src/a").exists()), (0, True), ended.out + ended.err)


@check("rv box close --all ends every box, and each project gets its own changes")
def close_all(proof):
    for project, word in ((proof.project, "first"), (proof.other, "second")):
        ended = proof.rv("workspace", "run", "--", "/bin/sh", "-c", "echo %s > src/a" % word, project=project)
        expect(ended.code, 0, ended.err)
    expect(len(proof.hosts()), 2)
    ended = proof.rv("box", "close", "--all")
    expect((ended.code, "2 boxes closed" in ended.err), (0, True), ended.out + ended.err)
    expect((proof.text("src/a"), (proof.other / "src/a").read_text()), ("first\n", "second\n"))
    proof.wait_gone()
    expect("no boxes" in proof.rv("box", "list").out, True)


def main(description=__doc__, make=Proof, checks=CHECKS):
    parser = argparse.ArgumentParser(description=description, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", required=True)
    parser.add_argument("--built", required=True)
    parser.add_argument("--only", help="run the checks whose name has these words, and the first")
    options = parser.parse_args()
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    config = home / ".config/rv"
    if config.exists() or config.is_symlink():
        print("%s exists: run this from an account that has no rv" % config, file=sys.stderr)
        return 2
    folder = Path(tempfile.mkdtemp(prefix="rv-commands-proof.", dir="/tmp"))
    try:
        proof = make(options.bin, options.built, folder, home)
        return 1 if box_proof.prove(proof, checks, (nothing_open,), options.only) else 0
    finally:
        for word in (str(folder), str(config)):
            for line in box_proof.processes(word):
                os.kill(int(line.split()[0]), signal.SIGKILL)
        for made in (folder, home / folder.name, config):
            shutil.rmtree(made, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
