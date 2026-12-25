#!/usr/bin/env python3
"""Rewind an agent in a running box with rv undo and rv term, with a real VM.

Usage: Scripts/firecracker-turns-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-start-proof.py takes and goes on from it. A shell
stands in for the agent and marks its turns with the command that an agent's
hooks run; no agent is signed in.
"""

import importlib.util
from pathlib import Path
import sys

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("start_proof", Path(__file__).with_name("firecracker-start-proof.py"))
start_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(start_proof)
commands_proof, expect = start_proof.commands_proof, start_proof.expect

CHECKS = [("no box is listed before the first command", commands_proof.nothing_open)]


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof(start_proof.Proof):
    def __init__(self, *arguments):
        super().__init__(*arguments)
        self.said = 0

    def shell(self):
        """A shell in the box, once rv noted how it found the project."""
        shell = self.at_terminal("box")
        self.tell(shell, "until rv-box-turns now | grep -q idle; do sleep 0.2; done")
        return shell

    def tell(self, shell, command):
        """Types a command into the shell; what came by the time it ended."""
        self.said += 1
        before = len(shell.text)
        shell.type("%s; echo said-$((%d + 0))\r" % (command, 1000 + self.said))
        return shell.until("said-%d" % (1000 + self.said))[before:]

    def turn(self, shell, command):
        """A turn of the agent, that `command` is the work of."""
        self.tell(shell, command + "; rv-box-turns checkpoint turn")

    def expect_first_turn(self, shell):
        """The box's files are as the first of the two turns left them."""
        found = self.tell(shell, "cat src/turned; ls src/more")
        expect(("first" in found, "No such file" in found), (True, True), found)

    def press(self, person, key, shown):
        """Presses a key in rv term, and waits for what it shows."""
        person.text = ""
        person.type(key)
        person.until(shown)

    def quit(self, person):
        """Leaves rv term, which must get rid of its last frame first."""
        person.type("q")
        person.rest()
        expect(person.end(), 0)

    def leave(self, shell):
        shell.type("exit\r")
        shell.until("box stopped")
        expect(shell.end(), 0)
        self.expect_no_box()


@check("rv undo lists the turns in a running box and takes back the last one, at a terminal only")
def undo(proof):
    before = proof.state()
    shell = proof.shell()
    proof.turn(shell, "echo first > src/turned")
    proof.turn(shell, "echo second > src/turned; echo more > src/more")
    listed = proof.rv("undo", "--list")
    expect((listed.code, "1  turn  2 files" in listed.out, "2  turn  1 file" in listed.out), (0, True, True), listed.out + listed.err)
    refused = proof.rv("undo")
    expect((refused.code, "at a terminal" in refused.out), (1, True), refused.out + refused.err)
    person = proof.at_terminal("undo")
    person.until("Rewound 2 files")
    expect(person.end(), 0)
    proof.expect_first_turn(shell)
    expect(proof.state(), before)
    proof.leave(shell)
    expect(proof.text("src/turned"), "first\n")


@check("rv term shows the running box and its last turn's changes, and takes that turn back once you say yes")
def term(proof):
    shell = proof.shell()
    proof.turn(shell, "echo first > src/turned")
    proof.turn(shell, "echo second > src/turned; echo more > src/more")
    person = proof.at_terminal("term")
    person.until("is waiting for you in")
    for key, shown in (
        ("\r", "2 files · "),  # the run's own page
        ("c", "Nothing changed since the last turn"),
        ("\x1b[C", "src/more"),  # the newest turn's
        ("\x1b", "rewind last turn"),
        ("u", "Rewind the last turn?"),
        ("\r", "Rewound the newest turn"),
    ):
        proof.press(person, key, shown)
    proof.expect_first_turn(shell)
    proof.quit(person)
    proof.leave(shell)


@check("rv term reopens a finished run's agent in this terminal, and takes the screen back when it ends")
def reopened(proof):
    ended = proof.rv("claude", "--", "--version")
    expect(ended.code, 0, ended.out + ended.err)
    proof.expect_no_box()
    person = proof.at_terminal("term")
    person.until("reopen")
    # There is no conversation to go on with, and Claude Code says so.
    proof.press(person, "e", "No conversation found")
    # Keys typed until rv term has the screen again are nobody's.
    person.text = ""
    person.until("Nothing is running")
    proof.quit(person)
    proof.expect_no_box()


if __name__ == "__main__":
    sys.exit(commands_proof.main(__doc__, Proof, CHECKS))
