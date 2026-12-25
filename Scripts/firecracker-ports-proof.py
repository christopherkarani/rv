#!/usr/bin/env python3
"""Open a box's dev server in the browser, once the person said yes, with a real VM.

Usage: Scripts/firecracker-ports-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-start-proof.py takes and goes on from it, and needs
xdg-open. A shell stands in for the agent, and a script for the browser.
"""

import importlib.util
from pathlib import Path
import sys
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("turns_proof", Path(__file__).with_name("firecracker-turns-proof.py"))
turns_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(turns_proof)
commands_proof, expect = turns_proof.commands_proof, turns_proof.expect
box_proof = commands_proof.box_proof

CHECKS = [("no box is listed before the first command", commands_proof.nothing_open)]
REQUEST = "Type y or n, then Enter: "


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof(turns_proof.Proof):
    """A person with a desktop, whose browser writes down what it is given."""

    def __init__(self, binaries, built, folder, home):
        super().__init__(binaries, built, folder, home)
        self.used = set()
        self.visits = folder / "visits"
        self.visits.touch()
        browser = folder / "browser"
        commands_proof.write(browser, '#!/bin/sh\necho "$1" >> %s\n' % self.visits, 0o755)
        # No desktop files, so xdg-open takes the browser that is named.
        self.environment.update(
            DISPLAY=":99", BROWSER=str(browser), XDG_DATA_DIRS=str(folder), XDG_CURRENT_DESKTOP="none")

    def serve(self, shell, port):
        """A dev server in the box, at the project's folder."""
        shell.type("python3 -m http.server %d --bind 127.0.0.1 >/dev/null 2>&1 & server=$!\r" % port)

    def new_port(self):
        """A port nobody has here, and not one the box's kernel hands out.

        rv remembers an answer for the project, so no two checks share one.
        """
        self.visits.write_text("")
        for port in range(3000, 4000):
            if port not in self.used and not box_proof.listens(port):
                self.used.add(port)
                return port
        raise AssertionError("no free port")

    def visited(self, wanted):
        deadline = time.monotonic() + 20
        while self.visits.read_text().split() != wanted and time.monotonic() < deadline:
            time.sleep(0.1)
        expect(self.visits.read_text().split(), wanted, "the browser's pages")


def addresses(port):
    """The addresses that `port` listens on here."""
    found = []
    for table in Path("/proc/net").glob("tcp*"):
        for line in table.read_text().splitlines()[1:]:
            local, state = line.split()[1], line.split()[3]
            if state == "0A" and int(local.split(":")[1], 16) == port:
                found.append(local.split(":")[0])
    return found


def wait_closed(port):
    deadline = time.monotonic() + 30
    while box_proof.listens(port):
        expect(time.monotonic() < deadline, True, "port %d is still open" % port)
        time.sleep(0.2)


@check("a dev server opens here and in the browser once you say yes, and later without a question")
def yes(proof):
    port = proof.new_port()
    shell = proof.shell()
    proof.serve(shell, port)
    asked = shell.until(REQUEST)
    expect("Open it at http://localhost:%d on this computer?" % port in asked, True, asked[-600:])
    expect(box_proof.listens(port), False, "open before the answer")
    # Keys meant for the agent, then another word, and an arrow key.
    shell.type("y\r")
    time.sleep(1)
    expect(box_proof.listens(port), False, "open before the question could be read")
    shell.type("only\r")
    shell.until("only\r\x1b[K  " + REQUEST)
    # Keys that come in one read with an arrow key are dropped with it.
    shell.type("\x1b[A")
    time.sleep(1)
    expect(box_proof.listens(port), False, "open after another word")
    shell.type("y\r")
    shell.until("box port %d is open on this computer: http://localhost:%d" % (port, port))
    expect(box_proof.fetch(port, "/src/b"), b"two\n")
    expect(addresses(port), ["0100007F"], "the addresses it listens on")
    proof.visited(["http://localhost:%d" % port])
    # The keys are the shell's again. Its server stops, and the port closes.
    proof.tell(shell, "kill $server; wait")
    wait_closed(port)
    shell.text = ""
    proof.serve(shell, port)
    shell.until("box port %d is open on this computer" % port)
    expect(REQUEST in shell.text, False, shell.text)
    expect(box_proof.fetch(port, "/src/b"), b"two\n")
    proof.leave(shell)
    wait_closed(port)
    # The next box remembers, and the page is opened once.
    shell = proof.shell()
    proof.serve(shell, port)
    shell.until("box port %d is open on this computer" % port)
    expect(REQUEST in shell.text, False, shell.text)
    proof.visited(["http://localhost:%d" % port])
    proof.leave(shell)


@check("a no keeps the port in the box for good, and what the box prints can't open a page")
def no(proof):
    port = proof.new_port()
    shell = proof.shell()
    # What rv-microvm tells rv when a page is to open, from the wrong side.
    proof.tell(shell, r"printf '\033]6973;rv-open-port;%d\007'" % port)
    proof.serve(shell, port)
    shell.until(REQUEST)
    time.sleep(1)
    shell.type("n\r")
    shell.until("box port %d stays in the box" % port)
    time.sleep(3)
    expect((box_proof.listens(port), proof.visits.read_text()), (False, ""))
    proof.leave(shell)
    shell = proof.shell()
    proof.serve(shell, port)
    shell.until("box port %d stays in the box" % port)
    expect((REQUEST in shell.text, box_proof.listens(port)), (False, False))
    proof.leave(shell)


@check("without a terminal nobody is asked, and nothing opens")
def piped(proof):
    port = proof.new_port()
    ended = proof.rv(
        "box", "--", "/bin/sh", "-c",
        "python3 -m http.server %d >/dev/null 2>&1 & sleep 2;"
        " python3 -c 'import socket; socket.create_connection((\"127.0.0.1\", %d))' && echo served; sleep 6; kill $!" % (port, port))
    printed = ended.out + ended.err
    expect(("served" in printed, "port %d" % port in printed, box_proof.listens(port)), (True, False, False), printed)


if __name__ == "__main__":
    sys.exit(commands_proof.main(__doc__, Proof, CHECKS))
