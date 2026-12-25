#!/usr/bin/env python3
"""Start the agents with rv claude, codex, agy, opencode and pi with a real VM.

Usage: Scripts/firecracker-agents-proof.py --bin DIR --built DIR [--only WORDS]

Takes what firecracker-start-proof.py takes and goes on from it: that one
proves what a box does with any command, and this one what rv does for an
agent. The account needs no rv, no ~/.claude.json and no keyring that keeps anything;
the host needs dbus-daemon, dbus-send, gnome-keyring-daemon and secret-tool.

The agents are the image's own. Nobody is signed in, and none of them is
asked for work with the made-up key, so nothing goes to a provider.
"""

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("start_proof", Path(__file__).with_name("firecracker-start-proof.py"))
start_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(start_proof)
commands_proof, expect, write = start_proof.commands_proof, start_proof.expect, start_proof.write

AGENTS = commands_proof.box_proof.MANIFEST["agents"]
KEY = "sk-made-up-for-this-proof-%s" % ("0123456789" * 3)

CHECKS = [("no box is listed before the first command", commands_proof.nothing_open)]


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


class Proof(start_proof.Proof):
    def __init__(self, *arguments):
        super().__init__(*arguments)
        # Else the first agent at a terminal sets rv up in this account.
        self.environment["CI"] = "1"

    def claude(self):
        """Claude Code at a terminal, open."""
        terminal = self.at_terminal("claude")
        terminal.until("Claude Code")
        return terminal

    def servers_beside(self):
        """The MCP servers rv laid out for the open agent, as another command
        in its box finds them."""
        ended = self.box("cat /run/rv/home-stage/*/owned/.rv/claude-mcp.json && echo")
        expect((ended.code, "claude is still working here" in ended.out), (0, True), ended.out + ended.err)
        return list(json.loads(ended.out.splitlines()[0])["mcpServers"])

    def leave(self, claude):
        """Ctrl-C twice, quickly enough for Claude Code to take it as one
        wish; again for as long as it was too busy to."""
        for _ in range(6):
            for _ in range(2):
                claude.type("\x03")
                time.sleep(0.3)
            try:
                claude.until("box stopped", 10)
                break
            except AssertionError:
                if claude.process.poll() is not None:
                    raise
        expect((claude.end(), "box stopped" in claude.text), (0, True), claude.text[-600:])


class Keyring:
    """An unlocked keyring of the proof's own, where rv finds it."""

    def __init__(self, proof):
        self.proof = proof
        self.started = []

    def __enter__(self):
        environment = dict(self.proof.environment, XDG_DATA_HOME=str(self.proof.bin.parents[2] / "data"))
        # rv takes the account's own bus where there is one.
        own = Path("/run/user/%d/bus" % os.getuid())
        address = "unix:path=%s" % own
        if not own.is_socket():
            bus = subprocess.Popen(
                ["dbus-daemon", "--session", "--nofork", "--print-address=1"], env=environment,
                stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            self.started.append(bus)
            address = bus.stdout.readline().strip()
        environment["DBUS_SESSION_BUS_ADDRESS"] = address
        self.address = address
        kept = list((self.proof.home / ".local/share/keyrings").glob("*.keyring"))
        expect(kept, [], "this account has a keyring already: run this from another one")
        self.end_empty_one()
        keyring = subprocess.Popen(
            ["gnome-keyring-daemon", "--foreground", "--unlock", "--components=secrets"], env=environment,
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, text=True)
        self.started.append(keyring)
        keyring.stdin.write("proof")
        keyring.stdin.close()
        deadline = time.monotonic() + 10
        while not self.answers():
            expect((keyring.poll(), time.monotonic() < deadline), (None, True), "the keyring did not start")
            time.sleep(0.05)
        self.proof.environment["DBUS_SESSION_BUS_ADDRESS"] = address
        return self

    def end_empty_one(self):
        """Ends the keyring that the bus started when an rv before this one
        looked for a key. It keeps nothing, and nobody has its password."""
        if not self.answers():
            return
        said = self.ask("GetConnectionUnixProcessID", "string:org.freedesktop.secrets")
        process = int(said.split("uint32")[1])
        # Any other keyring, KeePassXC for one, is somebody's.
        expect(Path("/proc/%d/comm" % process).read_text().strip(), "gnome-keyring-d",
               "this account has a keyring already: run this from another one")
        os.kill(process, signal.SIGTERM)
        deadline = time.monotonic() + 10
        while self.answers():
            expect(time.monotonic() < deadline, True, "the empty keyring did not end")
            time.sleep(0.05)

    def answers(self):
        """Whether a keyring is on the bus. Asking starts none."""
        return "boolean true" in self.ask("NameHasOwner", "string:org.freedesktop.secrets")

    def ask(self, method, *arguments):
        """What the bus itself says."""
        return subprocess.run(
            ["dbus-send", "--bus=" + self.address, "--dest=org.freedesktop.DBus", "--print-reply",
             "/org/freedesktop/DBus", "org.freedesktop.DBus." + method, *arguments],
            capture_output=True, text=True, check=True, timeout=10).stdout

    def __exit__(self, *_):
        self.proof.environment.pop("DBUS_SESSION_BUS_ADDRESS", None)
        for program in reversed(self.started):
            program.terminate()
            program.wait()


@check("each agent starts in the box under rv's name for it, and gives the version the image was built with")
def versions(proof):
    expect({agent["command"] for agent in AGENTS}, {"claude", "codex", "agy", "opencode", "pi"})
    for agent in AGENTS:
        ended = proof.rv(agent["command"], "--", "--version")
        # Antigravity's installer picks its version.
        shown = re.search(r"\d+\.\d+\.\d+", ended.out)
        right = shown and agent["version"] in (shown[0], "recorded")
        expect((ended.code, bool(right), "box stopped" in ended.out), (0, True, True),
               "%s %s: %s%s" % (agent["command"], agent["version"], ended.out, ended.err))
        # A start that takes two seconds shows its steps, a quicker one does not.
        expect("✓ Ready " in ended.err or "ready for boxes" in ended.err, True, ended.err)
    proof.expect_no_box()


@check("rv opencode without a box is refused, and starts nothing")
def not_boxed(proof):
    ended = proof.rv("opencode", "--executable", "/bin/sh", "--", "-c", "echo ran")
    expect((ended.code, ended.out, len(ended.err.splitlines())), (1, "", 2), ended.out + ended.err)
    proof.expect_no_box()


@check("an agent that can't work says so itself, and its exit status is rv's")
def signed_out(proof):
    ended = proof.rv("claude", "-p", "hi")
    expect((ended.code, "Not logged in" in ended.out, "ended with an error" in ended.out), (1, True, True),
           ended.out + ended.err)
    proof.expect_no_box()


@check("Claude Code opens at a terminal, is listed by name, keeps rv's files while it runs, and Ctrl-C twice ends it")
def terminal(proof):
    claude = proof.claude()
    listed = proof.rv("box", "list").out
    expect(("1 box" in listed, "claude · pts/" in listed), (True, True), listed)
    expect(proof.servers_beside(), [])
    proof.leave(claude)
    proof.expect_no_box()


@check("rv review reaches Claude's box: only root can change its script, and Claude's settings run it")
def review(proof):
    script = (commands_proof.box_proof.ROOT / "Sources/RVHooks/Resources/hosts/rv-review.py").read_bytes()
    turned = proof.rv("review", "on")
    expect((turned.code, "Review on" in turned.out), (0, True), turned.out + turned.err)
    try:
        claude = proof.claude()
        # Claude starts no session until somebody signs in, so the hook runs
        # here as its settings have it.
        ended = proof.box("""
            stat -c '%U %a' /.rv/rv-review
            sha256sum < /.rv/rv-review | cut -c1-64
            { echo x >> /.rv/rv-review; } 2>/dev/null || echo same
            rm -f /.rv/rv-review 2>/dev/null || echo there
            python3 - <<'END'
import json, os, subprocess
hooks = json.load(open("/home/rv/.claude/settings.json"))["hooks"]
commands = {name: [hook["command"] for group in hooks[name] for hook in group["hooks"]
                   if "/.rv/rv-review" in hook["command"]] for name in ("SessionStart", "Stop")}
print(*(len(found) for found in commands.values()))
event = json.dumps({"session_id": "proof", "cwd": os.getcwd(), "hook_event_name": "SessionStart"})
print(subprocess.run(commands["SessionStart"][0], shell=True, input=event, text=True).returncode)
END
            ls ~/.rv-review""")
        expect(ended.out.splitlines()[:7], [
            "root 755", hashlib.sha256(script).hexdigest(), "same", "there", "1 1", "0", "shell-1",
        ], ended.out + ended.err)
        proof.leave(claude)
        proof.expect_no_box()
        # Off again: the next Claude runs without it.
        proof.rv("review", "off")
        claude = proof.claude()
        ended = proof.box("grep -c rv-review /home/rv/.claude/settings.json")
        expect(ended.out.splitlines()[0], "0", ended.out + ended.err)
        proof.leave(claude)
    finally:
        proof.rv("review", "off")
    proof.expect_no_box()


@check("a key rv holds reaches a box as a stand-in, and the key itself is nowhere in it")
def stand_ins(proof):
    with Keyring(proof):
        stored = subprocess.run(
            [str(proof.bin / "rv"), "auth", "codex", "login", "--api-key", "--stdin"], input=KEY, text=True,
            env=proof.environment, cwd=proof.project, capture_output=True, timeout=60)
        expect(stored.returncode, 0, stored.stdout + stored.stderr)
        try:
            # The first start makes the project's profile.
            ended = proof.rv("codex", "--", "--version")
            # A quick start only counts the keys: this one, and the project's.
            said = "OPENAI_API_KEY" in ended.err or re.search(r"✓ Ready .* · 2 keys", ended.err)
            expect((ended.code, bool(said)), (0, True), ended.out + ended.err)
            [profile] = json.loads((proof.config / "runtime-resources.json").read_text())["profiles"]
            ended = proof.rv(
                "box", "--profile", profile["id"], "--", "/bin/sh", "-c",
                "echo $OPENAI_API_KEY; env | grep -c %s; grep -rl %s /run/rv ~ . 2>/dev/null | wc -l" % (KEY, KEY))
            key, *counts = ended.out.splitlines()[:3]
            expect((ended.code, key.startswith("sk-rvph_"), counts), (0, True, ["0", "0"]), ended.out + ended.err)
        finally:
            proof.rv("auth", "codex", "logout")
    proof.expect_no_box()


@check("a server only this computer can run stays out of a box that can't reach it, and rv says so once")
def servers(proof):
    settings = proof.home / ".claude.json"
    expect(settings.exists(), False)
    write(settings, json.dumps({"mcpServers": {
        "here": {"command": str(proof.home / "bin/server"), "args": []},
        "there": {"command": "python3", "args": ["-m", "server"]}}}))
    try:
        claude = proof.claude()
        expect("here off in boxes · sudo rv mcp custodian install" in claude.text, True, claude.text[-600:])
        expect(proof.servers_beside(), ["there"])
        proof.leave(claude)
        again = proof.rv("claude", "--", "--version")
        expect((again.code, "off in boxes" in again.err), (0, False), again.err)
    finally:
        settings.unlink()
    proof.expect_no_box()


if __name__ == "__main__":
    sys.exit(commands_proof.main(__doc__, Proof, CHECKS))
