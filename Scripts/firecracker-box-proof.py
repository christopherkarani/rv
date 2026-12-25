#!/usr/bin/env python3
"""Start rv boxes on Linux through rv-microvm, as rv does, and check them.

Usage: Scripts/firecracker-box-proof.py --bin DIR --built DIR [--only WORDS]

--bin holds rv-microvm, rv-isolation-exec and rv-guest-init.cpio, side by
side as rv installs them. --built holds what image/build-linux.sh wrote. The
host needs a usable /dev/kvm, git, e2fsprogs, and unshare (through sudo when
there is one) for the check that has no network.

Each check prints one JSON line. Exit 0 when every check passed, else 1: a
check that cannot run here has failed. Uses a new folder under /tmp and
removes it; stops no program it did not start.
"""

import argparse
import contextlib
import fcntl
import getpass
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import re
import secrets
import select
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = json.loads((ROOT / "Packages/rv-microvm/image/agent-image.json").read_text())
IMAGE = "%s@%s" % (MANIFEST["repository"], MANIFEST["digest"])
PROJECT = "/home/me/app"
CHECKS = []


def check(name):
    def register(body):
        CHECKS.append((name, body))
        return body

    return register


def expect(got, wanted, what=""):
    if got != wanted:
        raise AssertionError("%sgot %r, wanted %r" % (what and what + ": ", got, wanted))


def write(path, text, mode=0o644):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)


class Ended:
    def __init__(self, code, out, err):
        self.code, self.out, self.err = code, out, err

    def lines(self):
        expect(self.code, 0, "exit status (%s)" % self.err.strip())
        return self.out.splitlines()


class Box:
    """One project's box: its folder on this host and its own VM."""

    def __init__(self, proof, number):
        self.proof = proof
        # New each time: a box's holder answers to this name alone, so two
        # proofs at once would otherwise share one box.
        self.id = secrets.token_hex(16)
        self.state = proof.root / "projects" / self.id
        self.source = proof.folder / ("project-%d" % number)
        self.source.mkdir()

    def arguments(self, command, agent="shell", options=()):
        return [
            str(self.proof.helper), "run", "--root", str(self.proof.root), "--image", IMAGE,
            "--workspace", PROJECT, "--source", str(self.source), "--box-id", self.id, "--box-agent", agent,
            *options, "--", *command,
        ]

    def run(self, script, timeout=90, **options):
        ended = subprocess.run(
            self.arguments(["/bin/sh", "-c", script], **options), env=self.proof.environment,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=timeout)
        return Ended(ended.returncode, ended.stdout, ended.stderr)

    def wait_ended(self, seconds=40):
        """Until neither the holder nor Firecracker has the box any more."""
        for name in ("vm.lock", "disks.lock"):
            with open(self.state / name) as lock:
                deadline = time.monotonic() + seconds
                while True:
                    try:
                        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except BlockingIOError:
                        if time.monotonic() > deadline:
                            raise AssertionError("%s is still held after %d s" % (name, seconds)) from None
                        time.sleep(0.05)


class Terminal:
    """A run on a terminal of its own, as a person has it."""

    def __init__(self, box, command, rows=31, columns=97, **options):
        main, side = pty.openpty()
        self.main = main
        self.resize(rows, columns)
        self.process = subprocess.Popen(
            box.arguments(command, **options), env=dict(box.proof.environment, TERM="xterm-256color"),
            stdin=side, stdout=side, stderr=side, start_new_session=True,
            # Its own: Ctrl-C reaches rv until rv takes the keys itself.
            preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0))
        os.close(side)
        self.text = ""

    def resize(self, rows, columns):
        fcntl.ioctl(self.main, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))

    def type(self, text):
        os.write(self.main, text.encode())

    def until(self, wanted, seconds=60):
        """Reads until `wanted` was printed; all that came."""
        deadline = time.monotonic() + seconds
        while wanted not in self.text:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.main], [], [], left)[0]:
                raise AssertionError("no %r on the terminal, only %r" % (wanted, self.plain()))
            try:
                got = os.read(self.main, 65536)
            except OSError:
                got = b""
            if not got:
                raise AssertionError("the terminal closed before %r: %r" % (wanted, self.plain()))
            self.text += got.decode("utf-8", "replace")
        return self.text

    def plain(self):
        """The end of what came, without colours and cursor moves."""
        return re.sub(r"\x1b(\[[0-9;?<>=]*[@-~]|\][^\x07]*\x07|.)", "", self.text)[-3000:]

    def rest(self):
        """Reads until the terminal closes; all that came."""
        while True:
            try:
                got = os.read(self.main, 65536)
            except OSError:
                got = b""
            if not got:
                return self.text
            self.text += got.decode("utf-8", "replace")

    def end(self, seconds=30):
        try:
            return self.process.wait(seconds)
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait()
            os.close(self.main)


class Service:
    """A program of this host that listens on loopback, as rv's proxy does.

    Says its name and the path it was asked for; /bytes is DATA, and a POST
    is answered with the SHA-256 of what arrived.
    """

    DATA = bytes(range(251)) * 20000

    def __init__(self, name):
        class Handler(BaseHTTPRequestHandler):
            def answer(self, body):
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self):
                self.answer(Service.DATA if self.path == "/bytes" else ("%s %s\n" % (name, self.path)).encode())

            def do_POST(self):
                body = self.rfile.read(int(self.headers["Content-Length"]))
                self.answer((hashlib.sha256(body).hexdigest() + "\n").encode())

            def log_message(self, *_):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = "http://127.0.0.1:%d" % self.port

    def __enter__(self):
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        return self

    def __exit__(self, *_):
        self.server.shutdown()
        self.server.server_close()


def free_port():
    with socket.socket() as taken:
        taken.bind(("127.0.0.1", 0))
        return taken.getsockname()[1]


def fetch(port, path, seconds=60):
    """What the box's server on `port` answers this host, once it does."""
    # Straight to this host, whatever proxy the environment names.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    deadline = time.monotonic() + seconds
    while True:
        try:
            return opener.open("http://127.0.0.1:%d%s" % (port, path), timeout=30).read()
        except OSError:
            if time.monotonic() > deadline:
                raise
            time.sleep(0.2)


def listens(port):
    with socket.socket() as probe:
        return probe.connect_ex(("127.0.0.1", port)) == 0


class Proof:
    def __init__(self, binaries, built, folder):
        self.helper = Path(binaries).resolve() / "rv-microvm"
        self.built = Path(built).resolve()
        self.folder = folder
        self.home = folder / "home"
        self.home.mkdir()
        self.root = self.home / ".config/rv/microvm"
        keep = ("PATH", "HTTPS_PROXY", "https_proxy", "NO_PROXY", "no_proxy", "SSL_CERT_FILE")
        self.environment = {name: os.environ[name] for name in keep if name in os.environ}
        self.environment["HOME"] = str(self.home)
        self.box = Box(self, 0)
        # For the check of a box left alone, which takes five minutes.
        self.quiet = Box(self, 1)
        self.quiet_run = None

    def rv(self, *arguments, offline=False):
        command = [str(self.helper), *arguments, "--root", str(self.root)]
        if offline:
            command = no_network(command, self.environment)
        ended = subprocess.run(
            command, env=self.environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=300)
        return Ended(ended.returncode, ended.stdout, ended.stderr)


def turns(box, verb):
    """`rv-microvm turn`, which rv undo and rv term call."""
    ended = subprocess.run(
        [str(box.proof.helper), "turn", "--box-id", box.id, "--workspace", PROJECT, verb], env=box.proof.environment,
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60)
    return Ended(ended.returncode, ended.stdout, ended.stderr)


def no_network(command, environment):
    """`command` in a network namespace of its own, with nothing in it."""
    if os.getuid() == 0:
        door = ["unshare", "-n", "--"]
    elif shutil.which("sudo"):
        door = ["sudo", "-n", "unshare", "-n", "--", "sudo", "-n", "-u", getpass.getuser(), "env", "HOME=" + environment["HOME"]]
    else:
        door = ["unshare", "-rn", "--"]
    empty = subprocess.run([*door, "ls", "/sys/class/net"], capture_output=True, text=True)
    if empty.returncode != 0:
        raise AssertionError("cannot take the network away here: %s" % empty.stderr.strip())
    return [*door, *command]


# ---- the files a box starts from ----


@check("prepare fills an empty home, and is ready without a network")
def prepared(proof):
    expect(proof.rv("status", "--image", IMAGE).code, 1, "status before")
    ended = proof.rv("prepare", "--image", IMAGE, "--load", str(proof.built))
    expect(ended.code, 0, ended.err)
    expect(proof.rv("status", "--image", IMAGE, offline=True).lines(), ["ready"])


@check("a run without rv's copy of the project starts nothing")
def needs_source(proof):
    arguments = proof.box.arguments(["/bin/true"])
    at = arguments.index("--source")
    ended = subprocess.run(
        arguments[:at] + arguments[at + 2:], env=proof.environment, capture_output=True, text=True, timeout=30)
    expect((ended.returncode, "--source" in ended.stderr, proof.box.state.exists()), (64, True, False))


# ---- the first start ----


@check("the first start copies the project in: bytes, modes, links, git history, no build folders")
def first_start(proof):
    source = proof.box.source
    write(source / ".env", "KEY=stand-in\n", 0o600)
    write(source / "src/a.txt", "one\n")
    write(source / "src/b.txt", "two\n")
    write(source / "src/name with\ttab", "odd\n")
    write(source / "tool.sh", "#!/bin/sh\necho tool ran\n", 0o755)
    write(source / "node_modules/heavy/index.js", "left behind\n")
    write(source / ".gitignore", "node_modules\n.env\n")
    (source / "link").symlink_to("src/a.txt")
    (source / "outside").symlink_to("/etc/hostname")
    git = ["git", "-C", str(source), "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
    for step in (["init", "-q"], ["add", "-A"], ["commit", "-qm", "first"]):
        subprocess.run([*git, *step], check=True, env=proof.environment)
    ended = proof.box.run(
        "pwd; id -un; stat -c '%a %U' .env tool.sh; cat .env src/a.txt link; cat 'src/name with\ttab'; ./tool.sh;"
        "readlink link outside; ls -A node_modules | wc -l; git status --short | wc -l; git log --format=%s")
    expect(ended.lines(), [
        PROJECT, "rv", "600 rv", "755 rv", "KEY=stand-in", "one", "one", "odd", "tool ran", "src/a.txt",
        "/etc/hostname", "0", "0", "first"])


@check("another project's box starts beside it, and shares nothing with it")
def beside(proof):
    write(proof.quiet.source / "quiet.txt", "another project\n")
    # Left at its prompt from here on, for the check that it rests.
    proof.quiet_run = Terminal(proof.quiet, ["/bin/bash", "--norc", "-i"], agent="claude")
    proof.quiet_run.until("$ ")
    proof.quiet_run.type("ls; echo mine > /tmp/mine; echo sum-$((40 + 2))\r")
    text = proof.quiet_run.until("sum-42")
    expect(("quiet.txt" in text, "tool.sh" in text), (True, False), text)
    expect(proof.box.run("ls /tmp/mine quiet.txt 2>/dev/null; ls tool.sh").out, "tool.sh\n")


@check("exit statuses, stdout and stderr come back apart")
def statuses(proof):
    ended = proof.box.run("echo out; echo err >&2; exit 7")
    expect((ended.code, ended.out, ended.err.splitlines()[-1:]), (7, "out\n", ["err"]))
    expect(proof.box.run("kill -9 $$").code, 137)
    ended = subprocess.run(
        proof.box.arguments(["/no/such/program"]), env=proof.environment, stdin=subprocess.DEVNULL,
        capture_output=True, text=True, timeout=90)
    expect(ended.returncode in (125, 127), True, "a missing program ended with %d" % ended.returncode)


@check("rv hears that the agent runs before the agent does anything")
def handshake(proof):
    read, write_end = os.pipe()
    ended = subprocess.run(
        proof.box.arguments(["/bin/echo", "ran"], options=["--handshake-fd", str(write_end), "--nonce", "abc123"]),
        env=proof.environment, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90,
        pass_fds=[write_end])
    os.close(write_end)
    with os.fdopen(read) as pipe:
        expect((ended.returncode, ended.stdout, pipe.read()), (0, "ran\n", "abc123"))


@check("a person's terminal: its size, a resize, Ctrl-C and the exit status")
def terminal(proof):
    run = Terminal(proof.box, ["/bin/bash", "--norc", "-i"])
    run.until("$ ")
    run.type("stty size; echo TERM=$TERM\r")
    run.until("31 97")
    run.until("TERM=xterm-256color")
    run.resize(40, 120)
    os.kill(run.process.pid, signal.SIGWINCH)
    time.sleep(0.5)
    run.type("stty size\r")
    run.until("40 120")
    run.type("sleep 100\r")
    time.sleep(0.5)
    run.type("\x03")
    run.type("echo status-$?\r")
    run.until("status-130")
    run.type("exit 9\r")
    expect(run.end(), 9)


@check("a second agent joins the running box and gets a folder of its own, and one ending leaves the other")
def two_agents(proof):
    first = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude")
    first.until("$ ")
    first.type("cat /proc/sys/kernel/random/boot_id; pwd; echo mark > /tmp/shared\r")
    first.until(PROJECT + "\r\n")
    ended = proof.box.run("cat /proc/sys/kernel/random/boot_id /tmp/shared; pwd; git branch --show-current", agent="codex")
    boot, mark, folder, branch = ended.lines()
    expect((boot in first.text, mark, folder != PROJECT, branch != ""), (True, "mark", True, True), ended.out)
    first.type("echo still-$((40 + 2))\r")
    first.until("still-42")
    first.type("exit 0\r")
    expect(first.end(), 0)


@check("ending rv's run ends what it ran, and the box with it")
def killed_run(proof):
    # Bash's own `sleep` child too, which a signal to the shell alone would leave.
    run = subprocess.Popen(
        proof.box.arguments(["/bin/sh", "-c", "echo started; sleep 300; echo woke"]), env=proof.environment,
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    expect(run.stdout.readline(), "started\n")
    run.terminate()
    out, _ = run.communicate(timeout=30)
    expect((run.returncode != 0, out), (True, ""), "exit status %d" % run.returncode)
    proof.box.wait_ended()


@check("a person steps away from an agent, which goes on, and comes back to it")
def steps_away(proof):
    first = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude")
    first.until("$ ")
    first.type("kept=here; echo go-$((40 + 2))\r")
    first.until("go-42")
    first.type("\x1dd")
    first.until("rv-stepped-away")
    back = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude")
    back.type("echo still-$kept\r")
    back.until("still-here")
    back.type("exit 4\r")
    expect((back.end(), first.end()), (4, 4))


@check("rv lists an agent's turns and takes the last one back while the agent runs")
def undo(proof):
    run = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude")
    run.until("$ ")
    deadline = time.monotonic() + 30
    # rv records how the agent found the project first, beside the agent.
    while "idle" not in turns(proof.box, "now").out:
        expect(time.monotonic() < deadline, True, "no first checkpoint")
        time.sleep(0.2)
    # What an agent's own hook runs when its turn ends.
    run.type("echo turned > src/turned.txt; rv-box-turns checkpoint turn; echo turn-$((40 + 2))\r")
    run.until("turn-42")
    listed = [line.split("\t") for line in turns(proof.box, "list").lines()]
    expect([line[1:2] + line[3:] for line in listed[:1]], [["1", "turn", "1", "src/turned.txt"]])
    expect("undone" in turns(proof.box, "undo").lines()[-1], True)
    run.type("ls src/turned.txt; echo after-$((40 + 2))\r")
    run.until("after-42")
    expect("No such file" in run.text, True, run.text[-300:])
    run.type("exit 0\r")
    expect(run.end(), 0)
    proof.box.wait_ended()
    # rv's own words for a box that does not run.
    expect(turns(proof.box, "list").code, 69)


# ---- the walls ----


@check("the box has no network card and reaches nothing by itself")
def no_card(proof):
    ended = proof.box.run(
        "ls /sys/class/net; timeout 5 curl -sS http://1.1.1.1/ >/dev/null 2>&1; echo $?;"
        "timeout 5 getent hosts example.com; echo $?")
    lines = ended.lines()
    expect((lines[0], lines[1] != "0", lines[-1] != "0"), ("lo", True, True))


CONNECT = """python3 -c '
import socket, sys
for port in sys.argv[1:]:
    way = socket.socket(socket.AF_VSOCK, socket.SOCK_STREAM)
    way.settimeout(10)
    try:
        way.connect((2, int(port)))
        print("open")
    except OSError:
        print("shut")
' """


@check("a service rv relays answers at its own address, whole both ways, and nothing else of this host does")
def relays(proof):
    data = hashlib.sha256(Service.DATA).hexdigest()
    with Service("proxy") as proxy, Service("other") as other:
        script = "curl -sS {0}/hello; curl -sS {0}/bytes > /tmp/bytes; sha256sum < /tmp/bytes | cut -c 1-64;"
        script += "curl -sS --data-binary @/tmp/bytes {0}/;"
        script += "seq 1 40 | xargs -P 20 -I @ curl -sS {0}/@ | sort | uniq | wc -l;"
        script += "curl -s {1}/; echo $?;" + CONNECT + "{2} 22 {3}"
        ended = proof.box.run(
            script.format(proxy.url, other.url, other.port, proxy.port), options=["--relay-port", str(proxy.port)])
    expect(ended.lines(), ["proxy /hello", data, data, "40", "7", "shut", "shut", "open"])


@check("an agent that joins reaches its own run's services, and only while it runs")
def lanes(proof):
    with Service("first") as one, Service("second") as two:
        first = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude", options=["--relay-port", str(one.port)])
        first.until("$ ")
        ended = proof.box.run(
            "curl -sS %s/bytes | sha256sum | cut -c 1-64; curl -sS %s/x" % (two.url, one.url), agent="codex",
            options=["--relay-port", str(two.port)])
        expect(ended.lines(), [hashlib.sha256(Service.DATA).hexdigest(), "first /x"])
        first.type("curl -s %s/; echo second-$?; curl -sS %s/still\r" % (two.url, one.url))
        first.until("second-7")
        first.until("first /still")
        first.type("exit 0\r")
        expect(first.end(), 0)


@check("gh in the box reaches GitHub's API through rv's gateway, and no other host that way")
def github(proof):
    with Service("gateway") as gateway:
        ended = proof.box.run(
            "export GH_TOKEN=stand-in; gh config set http_unix_socket /run/rv/gh.sock; gh api user;"
            "curl -sS --unix-socket /run/rv/gh.sock http://api.github.com/repos/a/b;"
            "curl -sS --unix-socket /run/rv/gh.sock http://example.com/ | grep -c gateway",
            options=["--relay-port", str(gateway.port), "--gateway-port", str(gateway.port)])
    expect(ended.out.splitlines(), [
        "gateway /s/RV_GH_GITHUB/user", "gateway /s/RV_GH_GITHUB/repos/a/b", "0"], ended.err[-300:])


@check("this host reaches the ports it was given of the box, and no other")
def published(proof):
    given, granted, private = free_port(), free_port(), free_port()
    # What `rv box` writes when its owner lets a port the box opens out.
    proof.box.wait_ended()
    record = proof.box.state / "vm.json"
    record.write_text(json.dumps(dict(json.loads(record.read_text()), forwardAllowed=[granted])))
    script = "mkdir -p /tmp/www; cd /tmp/www; seq 1 500000 > big; for p in %d %d %d; do" % (given, granted, private)
    script += " python3 -m http.server $p --bind 127.0.0.1 >/dev/null 2>&1 & done; wait"
    run = subprocess.Popen(
        proof.box.arguments(["/bin/sh", "-c", script], options=["--publish-port", str(given)]), env=proof.environment,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        wanted = "".join("%d\n" % n for n in range(1, 500001)).encode()
        for port in (given, granted):
            expect(fetch(port, "/big") == wanted, True, "port %d whole" % port)
        expect(listens(private), False, "a port nobody let out")
    finally:
        run.terminate()
        run.wait(30)
    proof.box.wait_ended()
    expect((listens(given), listens(granted)), (False, False), "after the end")


@check("the agent cannot change rv's own files, its plan, its stage or a raw disk")
def rv_files(proof):
    paths = [
        "/.rv/rv-guest-relay", "/usr/local/sbin/rv-box-init", "/run/rv/box/plan", "/run/rv/home-stage/x", "/rv/stage/x",
        "/etc/passwd", "/dev/vda", "/dev/vdb", "/dev/vde", "/dev/vdf",
    ]
    script = "for p in %s; do (echo x >> $p) 2>/dev/null && echo $p; done;" % " ".join(paths)
    script += "(ls /rv/stage; head -c 1 /dev/vdb; mount -o remount,rw /run/rv/home-stage) >/dev/null 2>&1; echo $?;"
    script += "grep NoNewPrivs /proc/self/status | cut -f 2"
    lines = proof.box.run(script).lines()
    expect((lines[:-2], lines[-2] != "0", lines[-1]), ([], True, "1"))


# ---- later starts ----


@check("a later start brings the folder's changes in and keeps the box's own")
def refresh(proof):
    source = proof.box.source
    expect(proof.box.run("echo box > src/b.txt; echo made > src/made.txt; echo gone > /tmp/left").code, 0)
    proof.box.wait_ended()
    write(source / "src/a.txt", "one, edited\n")
    write(source / "src/new.txt", "new\n")
    write(source / ".env", "KEY=stand-in-2\n", 0o600)
    (source / "link").unlink()
    ended = proof.box.run(
        "cat src/a.txt src/b.txt src/new.txt src/made.txt .env; stat -c %a .env; ls link /tmp/left 2>/dev/null; true")
    expect(ended.lines(), ["one, edited", "box", "new", "made", "KEY=stand-in-2", "600"])
    expect("your folder's changes" in ended.err, True, ended.err)


@check("the agent's home, and what it built, are there at the next start")
def persists(proof):
    expect(proof.box.run("echo kept > ~/kept; echo built > node_modules/built").code, 0)
    proof.box.wait_ended()
    expect(proof.box.run("cat ~/kept node_modules/built").lines(), ["kept", "built"])


@check("rv's home files reach the agent's home, and it can read them where they came from but not change them")
def home_files(proof):
    token = "ab" * 16
    stage = proof.box.state / "home-stage" / token
    write(stage / "owned/.codex/auth.json", '{"stand": "in"}\n', 0o600)
    write(stage / "copied/.config/tool/settings", "mine\n", 0o600)
    ended = proof.box.run(
        "cat .codex/auth.json .config/tool/settings; stat -c '%a %U' .codex/auth.json;"
        .replace(" .c", " ~/.c") +
        "cd /run/rv/home-stage; ls; cat */owned/.codex/auth.json; (echo x > */owned/.codex/auth.json; rm -rf *) 2>/dev/null;"
        "cat */owned/.codex/auth.json", options=["--box-home-stage", token])
    expect(ended.lines(), ['{"stand": "in"}', "mine", "600 rv", token, '{"stand": "in"}', '{"stand": "in"}'])
    expect(stage.exists(), False, "the stage is still there")
    expect(proof.box.run("ls /run/rv/home-stage | wc -l").lines(), ["0"])


# ---- Claude's sign-in ----


@check("one sign-in to Claude serves every project's box, and signing out ends it in all of them")
def sign_in(proof):
    """With a file in the login's place: rv deletes it by name, and never looks in it."""
    login = '"$CLAUDE_SECURESTORAGE_CONFIG_DIR/.credentials.json"'
    folder = proof.root / "claude-login"
    other = Box(proof, 2)
    run = Terminal(proof.box, ["/bin/bash", "--norc", "-i"], agent="claude")
    run.until("$ ")
    # As Claude does it: a new file beside it, flushed, renamed over it.
    run.type("umask 022; cd $CLAUDE_SECURESTORAGE_CONFIG_DIR; for n in old new; do echo stand-in $n > .t;"
             " sync .t; mv .t .credentials.json; done; chmod 600 .credentials.json; cd; echo in-$((40 + 2))\r")
    run.until("in-42")
    expect([entry.name for entry in folder.iterdir()], [".credentials.json"])
    expect((folder / ".credentials.json").read_text(), "stand-in new\n")
    expect([path.stat().st_mode & 0o777 for path in (folder, folder / ".credentials.json")], [0o700, 0o600])

    seen = other.run("cat %s; stat -c '%%a %%U %%G' %s; mkdir $(dirname %s)/lock; echo by the other >> %s" % ((login,) * 4))
    expect(seen.lines(), ["stand-in new", "600 rv rv"], seen.err)
    run.type("cat %s; mkdir $(dirname %s)/lock; echo two-$((40 + 2))\r" % (login, login))
    run.until("two-42")
    expect(("by the other" in run.text, "File exists" in run.text), (True, True), run.text[-400:])

    # As `rv auth claude logout` does.
    (folder / ".credentials.json").unlink()
    run.type("ls %s; echo out-$((40 + 2))\r" % login)
    run.until("out-42")
    expect("No such file" in run.text, True, run.text[-300:])
    expect(other.run("ls -A /rv/claude-login; rmdir /rv/claude-login/lock").lines(), ["lock"])
    run.type("exit 0\r")
    expect(run.end(), 0)
    other.wait_ended()


@check("the folder with Claude's login leads nowhere else, takes nothing but files, and cannot fill the disk")
def share_holds(proof):
    folder = proof.root / "claude-login"
    secret = proof.folder / "secret"
    write(secret, "not for boxes\n")
    (folder / "link").symlink_to(secret)
    os.mkfifo(folder / "pipe")
    ended = proof.box.run("""
        cd /rv/claude-login || exit 9
        for t in "cat link" "cat pipe" "ln -s /etc/passwd mine" "ln /etc/hostname mine" "mkfifo mine" "touch lock/x"; do
          mkdir -p lock; timeout 5 $t > /dev/null 2>&1; echo "$t: $?"
        done
        head -c 3000000 /dev/zero > big; echo "big: $? $(stat -c %s big)"; rm big
        for n in $(seq 100); do true > f$n || break; done 2> /dev/null; ls | wc -l; rm -f f*; rmdir lock; ls -A
        umount /rv/claude-login 2> /dev/null; echo "umount: $?"; cat /dev/fuse 2> /dev/null; echo "fuse: $?"
        findmnt -no FSTYPE,OPTIONS /rv/claude-login | tr ', ' '\n\n' | grep -E '^(fuse|nosuid|nodev|noexec)$' | sort | xargs
        """, agent="claude")
    lines = ended.lines()
    expect([line.endswith(": 1") for line in lines[:6]], [True] * 6, lines)
    expect((lines[6].startswith("big: 1 "), int(lines[6].split()[2]) <= 1 << 20), (True, True), lines)
    expect(int(lines[7]) <= 64, True, lines)
    expect(lines[8:], ["umount: 32", "fuse: 1", "fuse nodev noexec nosuid"], ended.err)
    expect(sorted(entry.name for entry in folder.iterdir()), ["link", "pipe"])
    for name in ("link", "pipe"):
        (folder / name).unlink()


# ---- what ends by accident ----


def cut_short(proof, word, name):
    """Kills the box's process with `word` in its arguments while an agent works."""
    run = subprocess.Popen(
        proof.box.arguments(["/bin/sh", "-c", "echo %s > src/%s; sync; echo working; sleep 300" % (name, name)]),
        env=proof.environment, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    expect(run.stdout.readline(), "working\n")
    found = [
        int(line.split()[0]) for line in processes(proof.box.id) if word in line and "rv-isolation-exec " not in line]
    expect(len(found), 1, "%r processes" % word)
    os.kill(found[0], signal.SIGKILL)
    out, error = run.communicate(timeout=60)
    expect((run.returncode != 0, out), (True, ""), "exit status %d" % run.returncode)
    proof.box.wait_ended(seconds=10)
    expect(processes(proof.box.id), [], "processes")
    # Its disks were cut off in the middle, as by a power failure.
    expect(proof.box.run("cat src/" + name).lines(), [name])
    return error


@check("a VM that dies ends the run with a failure, and the next start has what was written")
def dead_vm(proof):
    expect("could not be left" in cut_short(proof, "--config-file", "vm"), True)


@check("a killed holder takes its VM with it, and the next start has what was written")
def dead_holder(proof):
    cut_short(proof, " hold ", "holder")


@check("a box left alone rests: no processor time until a key wakes it, with the right clock")
def rests(proof):
    if proof.quiet_run is None:
        beside(proof)
    run, roster = proof.quiet_run, proof.quiet.state / "seats.json"
    deadline = time.monotonic() + 540
    while json.loads(roster.read_text()).get("restingSince") is None:
        expect(time.monotonic() < deadline, True, "it did not rest")
        time.sleep(1)
    vm = [int(line.split()[0]) for line in processes(proof.quiet.id) if "--config-file" in line]

    def used():
        """The states of the VM's processes, and the processor time they used."""
        fields = [Path("/proc/%d/stat" % pid).read_text().rsplit(")", 1)[1].split() for pid in vm]
        return [field[0] for field in fields], sum(int(field[11]) + int(field[12]) for field in fields)

    states, before = used()
    # Long enough that a clock which stood still would show it below.
    time.sleep(10)
    expect((len(vm) > 0, set(states), used()[1] - before), (True, {"T"}, 0))
    run.type("echo clock-$(date +%s); echo awake-$((40 + 2))\r")
    guest = int(run.until("awake-42", seconds=20).rsplit("clock-", 1)[1].split()[0])
    expect(abs(guest - time.time()) < 4, True, "the box's clock is %d s off" % (guest - time.time()))
    deadline = time.monotonic() + 10
    while json.loads(roster.read_text()).get("restingSince") is not None:
        expect(time.monotonic() < deadline, True, "its roster still says that it rests")
        time.sleep(0.1)
    run.type("exit 6\r")
    expect(run.end(), 6)
    proof.quiet.wait_ended()


# ---- the end ----


@check("the agent's edits are left for rv to bring home")
def comes_home(proof):
    expect(proof.box.run("echo 'from the box' > src/home.txt; chmod 700 src/home.txt").code, 0)
    proof.box.wait_ended()
    with tarfile.open(proof.box.state / "homecoming/tree.tar") as tree:
        member = tree.getmember("./src/home.txt")
        expect((tree.extractfile(member).read(), member.mode & 0o777), (b"from the box\n", 0o700))
        names = tree.getnames()
    expect([name for name in names if name.startswith("./node_modules/")], [], "build folders in the archive")


@check("when the last agent ends, the VM ends: clean disks and nothing left running or behind")
def ends_clean(proof):
    expect(proof.box.run("sleep 300 & echo left something running").lines(), ["left something running"])
    # Longer is a VM that was asked to end and had to be killed.
    proof.box.wait_ended(seconds=10)
    state = proof.box.state
    # Claude's login is a folder of this host's, never a disk of the box's.
    expect(sorted(disk.stem for disk in state.glob("*.ext4")), ["build", "home", "project"])
    for name in ("project", "home", "build"):
        disk = str(state / (name + ".ext4"))
        expect(subprocess.run(["e2fsck", "-fn", disk], capture_output=True).returncode, 0, "e2fsck " + name)
        header = subprocess.run(["dumpe2fs", "-h", disk], capture_output=True, text=True, check=True).stdout
        expect("needs_recovery" in header, False, "journal of " + name)
        expect(os.stat(disk).st_mode & 0o777, 0o600, "mode of " + name)
    expect((state / "boot").exists(), False, "the boot folder is still there")
    expect(processes(proof.box.id), [], "processes")


def processes(word):
    """The programs with `word` in their arguments, but for this one: "<pid> <arguments>"."""
    found = []
    for entry in Path("/proc").iterdir():
        if not entry.name.isdigit() or int(entry.name) == os.getpid():
            continue
        try:
            arguments = (entry / "cmdline").read_bytes().replace(b"\0", b" ").decode("utf-8", "replace")
        except OSError:
            continue
        if word in arguments:
            found.append("%s %s" % (entry.name, arguments))
    return found


@check("a guest kernel that changed on disk starts nothing")
def changed_kernel(proof):
    kernel = next((proof.root / "images").glob("*.kernel"))
    before = kernel.read_bytes()
    kernel.chmod(0o600)
    try:
        kernel.write_bytes(before[:-1] + bytes([before[-1] ^ 1]))
        ended = proof.box.run("echo ran")
        expect((ended.code, ended.out, "its file changed" in ended.err), (125, "", True))
    finally:
        kernel.write_bytes(before)
        kernel.chmod(0o400)


def prove(proof, checks, needed, only=None):
    """Runs `checks` in order, a JSON line for each; how many failed. With
    `only`, those whose name has these words, and the `needed` ones."""
    failed = 0
    for name, body in checks:
        if only and body not in needed and only not in name:
            continue
        started = time.monotonic()
        line = {"check": name, "result": "PASS"}
        try:
            body(proof)
        except (AssertionError, OSError, subprocess.SubprocessError, StopIteration, KeyError) as error:
            line.update(result="FAIL", detail=str(error)[-1200:])
            failed += 1
        line["seconds"] = round(time.monotonic() - started, 1)
        print(json.dumps(line), flush=True)
    if failed:
        for log in (proof.root / "projects").glob("*/holder.log"):
            sys.stderr.write("--- %s\n%s" % (log, log.read_text()[-3000:]))
    print(json.dumps({"checks": len(checks), "failed": failed}))
    return failed


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", required=True)
    parser.add_argument("--built", required=True)
    parser.add_argument("--only", help="run the checks whose name has these words, and what they need")
    options = parser.parse_args()
    folder = Path(tempfile.mkdtemp(prefix="rv-box-proof.", dir="/tmp"))
    proof = Proof(options.bin, options.built, folder)
    try:
        return 1 if prove(proof, CHECKS, (prepared, first_start), options.only) else 0
    finally:
        for line in processes(str(proof.root)):
            # Or it has ended by now.
            with contextlib.suppress(ProcessLookupError):
                os.kill(int(line.split()[0]), signal.SIGKILL)
        shutil.rmtree(folder, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
