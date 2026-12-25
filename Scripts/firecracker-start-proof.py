#!/usr/bin/env python3
"""Start boxes with `rv box` on Linux with a real VM.

Usage: Scripts/firecracker-start-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-commands-proof.py takes, needs the same account without
an rv of its own, and goes on from it: that one proves the ways to end a box,
and this one the ways to start it, and that the work comes home when what ran
in the box ends.
"""

import importlib.util
import os
from pathlib import Path
import sys
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "commands_proof", Path(__file__).with_name("firecracker-commands-proof.py"))
commands_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(commands_proof)
workspace_proof, expect, write = commands_proof.workspace_proof, commands_proof.expect, commands_proof.write

CHECKS = [("no box is listed before the first command", commands_proof.nothing_open)]


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof(commands_proof.Proof):
    def box(self, script):
        return self.rv("box", "--", "/bin/sh", "-c", script)

    def expect_no_box(self):
        expect((self.copies(), self.hosts()), ([], []))
        self.wait_gone()
        expect("no boxes" in self.rv("box", "list").out, True)

    def undo(self):
        terminal = self.at_terminal("undo")
        terminal.until("[Y/n]")
        terminal.type("y\r")
        terminal.until("Put back")
        expect(terminal.end(), 0)


@check("what can't be a box is refused in one line with one fix, and starts nothing")
def refused(proof):
    before = proof.state()
    for arguments, project, words in (
            (["--mac", "--", "true"], None, "Mac boxes need a Mac."),
            (["--mac", "claude"], None, "Mac boxes need a Mac."),
            (["setup", "mac"], None, "Mac boxes need a Mac."),
            ([], None, "needs a terminal."),
            (["--", "true"], proof.home, "Your home folder can't be a box."),
            (["--profile", "nope", "--", "true"], None, "No profile nope serves")):
        ended = proof.rv("box", *arguments, project=project)
        lines = ended.err.splitlines()
        expect((ended.code != 0, len(lines), words in lines[0], lines[1].startswith("  > ")), (True, 2, True, True),
               "rv box %s: %s%s" % (" ".join(arguments), ended.out, ended.err))
    proof.expect_no_box()
    expect(proof.state(), before)


@check("a command runs in the VM, and its changes are in the project when it ends")
def command(proof):
    before = proof.state()
    ended = proof.box(
        "uname -n; ls /sys/class/net; cat src/a; grep -c %s .env; echo box > src/a; echo new > src/new; rm src/b; exit 7"
        % workspace_proof.KEY)
    expect((ended.code, ended.out.splitlines()[:4]), (7, ["rv-box", "lo", "one", "0"]), ended.out + ended.err)
    expect(("changed 3 files" in ended.out, "rv undo takes it back" in ended.out), (True, True), ended.out)
    for words in ("rv masked 1 key", 'rv left "pipe" out of the box', "✓ sealed", "no network card", "ready in"):
        expect(words in ended.err, True, "%s: %s" % (words, ended.err))
    proof.expect_no_box()
    after = {**before, "src/a": "box\n", "src/new": "new\n"}
    del after["src/b"]
    expect(proof.state(), after)
    proof.undo()
    expect(proof.state(), before)


@check("public HTTPS works through rv")
def https(proof):
    # --insecure: whether the answer comes, on a network that signs TLS anew too.
    ended = proof.box("curl -sS --insecure -o /dev/null -w '%{http_code}\\n' https://github.com/")
    expect((ended.code, ended.out.splitlines()[0]), (0, "200"), ended.out + ended.err)
    proof.expect_no_box()


@check("rv box alone is a shell in the box, which starts at the top of the project")
def shell(proof):
    terminal = proof.at_terminal("box", folder=proof.project / "src")
    terminal.until("starts in %s" % proof.shown)
    terminal.type("pwd; echo typed > src/typed; echo do''ne\r")
    expect(str(proof.project) in terminal.until("done"), True)
    expect(proof.text("src/typed"), None)
    listed = proof.rv("box", "list").out
    expect((proof.shown in listed, "bash · pts/" in listed, "shell" in listed), (True, True, False), listed)
    terminal.type("exit\r")
    terminal.until("box stopped")
    expect((terminal.end(), proof.text("src/typed")), (0, "typed\n"))
    proof.expect_no_box()


@check("a second terminal joins the box, and the work comes home when the last one leaves")
def joins(proof):
    first = proof.at_terminal("box")
    first.until("ready in")
    second = proof.at_terminal("box", "--", "/bin/sh", "-c", "echo he''re; read line; echo $line > src/second")
    second.until("here")
    expect(len(proof.hosts()), 1)
    listed = proof.rv("box", "list").out
    expect(("1 box" in listed, "bash · pts/" in listed, "sh · pts/" in listed), (True, True, True), listed)
    first.type("echo first > src/first; exit\r")
    first.until("sh is still working here")
    expect((first.end(), proof.text("src/first")), (0, None))
    second.type("words\r")
    second.until("box stopped")
    expect((second.end(), proof.text("src/first")), (0, "first\n"))
    # What was made beside the first terminal's work is a branch of its own.
    expect(proof.git("show", "rv/shell-1:src/second"), "words\n")
    proof.expect_no_box()


@check("Ctrl-C while a box starts ends the start and leaves nothing")
def stopped(proof):
    before = proof.state()
    for seconds in (0.1, 1):
        terminal = proof.at_terminal("box", "--", "/bin/sh", "-c", "sleep 20; echo changed > src/a")
        terminal.until("starting the")
        time.sleep(seconds)
        terminal.type("\x03")
        shown = terminal.rest()
        # A second is enough for a fast machine to start the box: Ctrl-C then
        # ended the command in it.
        started = seconds == 1 and "Nothing started" not in shown
        expect((terminal.end(), "ready in" in shown, "box done" in shown), (130, started, started), shown[-600:])
        proof.expect_no_box()
    expect(proof.state(), before)


@check("a file that is one with a file outside the project changes in the project alone")
def linked(proof):
    store = proof.project.with_name("store")
    write(store / "package.js", "stored\n")
    os.link(store / "package.js", proof.project / "src/package.js")
    ended = proof.box("cat src/package.js; echo patched > src/package.js")
    expect((ended.code, ended.out.splitlines()[0]), (0, "stored"), ended.out + ended.err)
    expect((proof.text("src/package.js"), (store / "package.js").read_text()), ("patched\n", "stored\n"))
    proof.expect_no_box()


if __name__ == "__main__":
    sys.exit(commands_proof.main(__doc__, Proof, CHECKS))
