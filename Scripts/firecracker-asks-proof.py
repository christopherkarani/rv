#!/usr/bin/env python3
"""Answer what a box asks with `rv box approve` and `rv box decline`, with a real VM.

Usage: Scripts/firecracker-asks-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-start-proof.py takes and goes on from it. --bin holds
rvd too, and rv and rvd are from a test-owner-presence build
(docs/security/test-owner-presence.md), so that a password made up here stands
in for the account's. RV_PROOF_CERTIFICATES names a folder with server.pem and
server.key for localhost, from a CA this process tree trusts:
firecracker-asks-e2e.sh makes both and starts this.

The provider is a server of this script's, so the made-up key goes nowhere.
"""

import http.server
import importlib.util
import json
import os
from pathlib import Path
import ssl
import subprocess
import sys
import threading
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("start_proof", Path(__file__).with_name("firecracker-start-proof.py"))
start_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(start_proof)
commands_proof, expect, write = start_proof.commands_proof, start_proof.expect, start_proof.write

KEY = "sk-made-up-for-this-proof-%s" % ("0123456789" * 3)
PASSWORD = "the test owner's own words"
CHECKS = [("no box is listed before the first command", commands_proof.nothing_open)]


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Provider(http.server.ThreadingHTTPServer):
    """An HTTPS server on localhost that writes down what reached it."""

    def __init__(self, certificates):
        came = self.came = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def answer(self):
                body = self.rfile.read(int(self.headers.get("Content-Length") or 0)).decode()
                came.append((self.command, self.path, body, self.headers.get("Authorization")))
                self.send_response(200)
                self.send_header("Content-Length", "0")
                self.end_headers()

            do_GET = do_POST = answer

            def log_message(self, *_):
                pass

        super().__init__(("127.0.0.1", 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(certificates / "server.pem", certificates / "server.key")
        self.socket = context.wrap_socket(self.socket, server_side=True)
        threading.Thread(target=self.serve_forever, daemon=True).start()


class Proof(start_proof.Proof):
    """An account with rvd running, and one key whose POSTs need a yes."""

    def __init__(self, *arguments):
        super().__init__(*arguments)
        self.environment.update(PROOF_KEY=KEY, RV_TEST_OWNER_PASSWORD=PASSWORD)
        self.provider = Provider(Path(os.environ["RV_PROOF_CERTIFICATES"]))
        self.rvd = None

    def start_rvd(self):
        log = open(self.bin.parents[2] / "rvd.log", "ab")
        self.rvd = subprocess.Popen(
            [str(self.bin / "rvd")], env=self.environment, stdin=subprocess.DEVNULL, stdout=log, stderr=log)
        deadline = time.monotonic() + 30
        while self.rv("box", "asks").code != 0:
            if time.monotonic() > deadline or self.rvd.poll() is not None:
                raise AssertionError("rvd does not answer: %s" % self.rv("box", "asks").err)
            time.sleep(0.2)

    def stop_rvd(self):
        self.rvd.terminate()
        self.rvd.wait(30)

    def running(self):
        """What runs of rv, but for its service: that outlives every box."""
        return [line for line in super().running() if not line.split()[1].endswith("/rvd")]

    def asks(self):
        ended = self.rv("box", "asks", "--json")
        expect(ended.code, 0, ended.err)
        return json.loads(ended.out)["asks"]

    def one_ask(self, seconds=30):
        """The one ask that waits, once it does."""
        deadline = time.monotonic() + seconds
        while not (asks := self.asks()):
            if time.monotonic() > deadline:
                raise AssertionError("no ask came")
            time.sleep(0.2)
        expect(len(asks), 1)
        return asks[0]

    def program(self, then):
        """A box whose program runs `then`, where `send` posts and prints the
        answer's status and rv's reason."""
        send = (
            "send() { curl -sS -o /tmp/said -w '%{http_code}' -H \"Authorization: Bearer $PROOF_KEY\""
            " --data amount=1 \"$PROOF_BASE_URL/charges\"; echo \" $(cat /tmp/said)\"; }; ")
        return self.at_terminal("box", "--profile", "proof", "--", "/bin/sh", "-c", send + then)

    def answer(self, word, password=PASSWORD):
        """What the owner is told at a terminal, and rv's exit status."""
        before = self.environment["RV_TEST_OWNER_PASSWORD"]
        self.environment["RV_TEST_OWNER_PASSWORD"] = password
        try:
            person = self.at_terminal("box", word)
        finally:
            self.environment["RV_TEST_OWNER_PASSWORD"] = before
        said = person.rest()
        return person.end(), said


@check("a request that needs a yes waits, and rv box asks shows what it is")
def waits(proof):
    write(proof.config / "secrets.json", json.dumps({"version": 1, "secrets": [{
        "name": "PROOF_KEY", "source": {"hostEnvironment": {"variable": "PROOF_KEY"}},
        "delivery": {"gateway": {
            "upstream": "https://localhost:%d/v1" % proof.provider.server_address[1], "baseURLEnv": "PROOF_BASE_URL",
            "placeholderPrefix": "sk-", "approve": [{"methods": ["POST"], "path": "/v1/charges"}]}}}]}), 0o600)
    write(proof.config / "runtime-resources.json", json.dumps({"version": 1, "profiles": [dict(
        id="proof", projects=[str(proof.project)], secrets=["PROOF_KEY"],
        **{empty: [] for empty in (
            "executableLinks", "readFiles", "readTrees", "writeTrees", "credentials", "environment")})]}), 0o600)
    proof.start_rvd()
    expect("nothing waits for you" in proof.rv("box", "asks").out, True)
    # It sends the same request until it gets through, and then once more.
    proof.agent = proof.program(
        "until got=$(send); expr \"$got\" : 200 >/dev/null; do sleep 1; done; echo first $got; echo second $(send)")
    ask = proof.one_ask()
    expect((ask["method"], ask["host"], ask["path"], ask["secret"], ask["bytes"]),
           ("POST", "localhost", "/v1/charges", "PROOF_KEY", 8), str(ask))
    shown = proof.rv("box", "asks").out
    for words in ("1 waits for you", "POST localhost/v1/charges", "with PROOF_KEY", "box for %s" % proof.shown,
                  "rv box approve %s" % ask["id"]):
        expect(words in shown, True, "%s: %s" % (words, shown))
    expect((KEY in shown, proof.provider.came), (False, []))


@check("a wrong password, and an answer without a terminal, let nothing through")
def refused(proof):
    ended = proof.rv("box", "approve")
    expect((ended.code != 0, "your own terminal" in ended.err), (True, True), ended.out + ended.err)
    code, said = proof.answer("approve", password="not the owner's")
    expect((code != 0, "Approved" in said), (True, False), said)
    expect((len(proof.asks()), proof.provider.came), (1, []))


@check("rv box approve lets that request through, once")
def approved(proof):
    code, said = proof.answer("approve")
    expect((code, "Let this through once?" in said, "Approved, once" in said), (0, True, True), said)
    proof.agent.until("first 200")
    expect(proof.provider.came, [("POST", "/v1/charges", "amount=1", "Bearer " + KEY)])


@check("the same request again waits for a new yes, and rv box decline refuses it")
def declined(proof):
    proof.one_ask()
    code, said = proof.answer("decline")
    expect((code, "Nothing was sent" in said), (0, True), said)
    # At once, not when the box has waited long enough.
    proof.agent.until("second 403", seconds=10)
    proof.agent.until("was denied")
    shown = proof.agent.rest()
    expect((proof.agent.end(), KEY in shown), (0, False), proof.agent.plain())
    expect((len(proof.provider.came), proof.asks()), (1, []))
    proof.expect_no_box()


@check("without rv's service the request is refused, and rv says why nobody can be asked")
def no_service(proof):
    proof.stop_rvd()
    agent = proof.program("echo sent $(send)")
    agent.until("sent 403")
    agent.until("no approver is available")
    agent.rest()
    expect((agent.end(), len(proof.provider.came)), (0, 1), agent.plain())
    ended = proof.rv("box", "asks")
    expect((ended.code != 0, "rvd is not reachable" in ended.err), (True, True), ended.out + ended.err)
    proof.expect_no_box()


if __name__ == "__main__":
    sys.exit(commands_proof.main(__doc__, Proof, CHECKS))
