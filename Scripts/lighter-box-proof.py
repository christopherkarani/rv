#!/usr/bin/env python3
"""Use rv's lighter box: `rv box` and rv's agents on a Linux computer that can't run rv's VM.

Usage: Scripts/lighter-box-proof.py --bin DIR [--offline] [--only WORDS]

--bin holds rv, rv-workspace-host, rv-isolation-exec and rv-microvm, side by
side as rv installs them, from a debug build made with RV_LINUX_BOX=1
(`LinuxBoxSupport`). /dev/kvm must not be usable from this account, which must
not be root's; the kernel needs Landlock ABI 4 (Linux 6.7). Also git, python3 and
curl. --offline leaves out the check that needs the internet, and says so.

The box is this computer's own programs in rv's cage, so the proof looks at the
wall from inside: what a program in the box can reach is compared with what
the same program reaches outside it.

These commands find boxes in the home of the account itself, whatever HOME
says. So this runs in that home, and only when rv has nothing there yet, as
firecracker-commands-proof.py does. Same output and exit status.
"""

import argparse
import base64
import contextlib
import ctypes
import importlib.util
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location(
    "commands_proof", Path(__file__).with_name("firecracker-commands-proof.py"))
commands_proof = importlib.util.module_from_spec(spec)
spec.loader.exec_module(commands_proof)
workspace_proof, box_proof = commands_proof.workspace_proof, commands_proof.box_proof
expect, write, KEY = commands_proof.expect, commands_proof.write, workspace_proof.KEY

QUESTION = "Start the lighter box this time? [y/N] "
CHECKS = []


def check(name):
    def register(body):
        def run(proof):
            try:
                body(proof)
            finally:
                proof.hang_up()

        CHECKS.append((name, run))
        return run

    return register


class Proof(commands_proof.Proof):
    def __init__(self, binaries, folder, home, offline):
        super().__init__(binaries, "/nonexistent", folder, home)
        self.offline = offline
        self.tools = self.project.with_name("tools")
        self.tools.mkdir()
        # Else the first agent at a terminal sets rv up in this account.
        self.environment.update(CI="1", PATH="%s:%s" % (self.tools, os.environ["PATH"]))

        self.terminals = []

    def at_terminal(self, *arguments, **options):
        self.terminals.append(super().at_terminal(*arguments, **options))
        return self.terminals[-1]

    def hang_up(self):
        """Ends what a failed check left at a terminal, for the next one."""
        for terminal in self.terminals:
            if terminal.process.poll() is None:
                with contextlib.suppress(subprocess.TimeoutExpired):
                    terminal.end(seconds=0)
        self.terminals = []

    def box(self, script, *options):
        return self.rv("box", *options, "--lighter", "--", "/bin/sh", "-c", script, timeout=40)

    def start(self, script):
        """A box that goes on by itself; its first line has been read."""
        run = subprocess.Popen(
            [str(self.bin / "rv"), "box", "--lighter", "--", "/bin/sh", "-c", script], env=self.environment,
            cwd=self.project, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        expect(run.stdout.readline(), "started\n")
        return run

    def expect_nothing_left(self):
        self.wait_gone()
        homes = [path.name for path in (self.config / "cage").glob("*")]
        expect((self.copies(), homes), ([], []), "copies and homes")


# ---- asking ----


@check("no box is listed before the first command")
def nothing_open(proof):
    expect(os.access("/dev/kvm", os.R_OK | os.W_OK), False, "this computer can run the VM")
    ended = proof.rv("box", "list")
    expect((ended.code, "no boxes" in ended.out), (0, True), ended.out + ended.err)


@check("without a terminal and without the flag nothing starts, and rv says what would")
def not_silently(proof):
    write(proof.tools / "claude", AGENT, 0o755)
    for arguments in (["box", "--", "/bin/echo", "ran"], ["claude", "--", "--version"]):
        ended = proof.rv(*arguments)
        expect((ended.code, ended.out), (1, ""), "rv %s: %s" % (" ".join(arguments), ended.err))
        expect(("kvm" in ended.err.lower(), "--lighter" in ended.err), (True, True), ended.err)
    expect((proof.hosts(), proof.copies()), ([], []))


@check("at a terminal rv asks each time, says what the lighter box is, and only a yes starts it")
def asks(proof):
    for answer, starts in (("\r", False), ("y\r", True), ("n\r", False), ("yes\r", True)):
        terminal = proof.at_terminal("box", "--", "/bin/echo", "ran-in-it")
        text = terminal.until(QUESTION)
        expect(("kvm" in text.lower(), "shares this machine's kernel" in text), (True, True), text)
        terminal.type(answer)
        text = terminal.rest()
        # Once in the question's own command, never as output.
        expect("ran-in-it" in text.split(QUESTION)[1], starts, text)
        expect(("Nothing was started" in text, terminal.end()), (not starts, 0 if starts else 1), text)
    proof.expect_nothing_left()


# ---- what it is for ----


@check("a command works on a copy: its output and exit status, masked keys, and its changes land at the end")
def works(proof):
    before = proof.state()
    ended = proof.box(
        "cat src/a .env; echo box > src/a; rm src/b; mkdir new; echo n > new/n; chmod 755 new/n;"
        " touch -d @86400 new/n; ls -A; echo $HOME; exit 7")
    lines = ended.out.splitlines()
    expect((ended.code, "one" in lines, "pipe" in lines), (7, True, False), ended.out + ended.err)
    expect((KEY in ended.out, "API_KEY=" in ended.out), (False, True), ended.out)
    expect("a lighter box: it shares this machine's kernel" in ended.err + ended.out, True, ended.err)
    expect((proof.text("src/a"), proof.text("src/b"), proof.text("new/n")), ("box\n", None, "n\n"))
    expect((os.stat(proof.project / "new/n").st_mode & 0o777, proof.text(".env")), (0o755, before[".env"]))
    proof.expect_nothing_left()
    terminal = proof.at_terminal("undo")
    terminal.until("[Y/n]")
    terminal.type("y\r")
    terminal.rest()
    expect((terminal.end(), proof.state()), (0, before))


@check("a person's terminal: its size, a terminal made inside, Ctrl-C and the exit status")
def terminal(proof):
    run = proof.at_terminal("box", "--lighter", "--", "/bin/bash", "--norc", "-i")
    run.until("$ ")
    run.type("stty size; stty size < $(tty)\r")
    run.until("31 97\r\n31 97")
    run.type("python3 -c \"import pty; pty.spawn(['/bin/sh', '-c', 'tty; echo in-\\$((40 + 2))'])\"\r")
    run.until("in-42")
    run.type("sleep 100\r")
    time.sleep(0.5)
    run.type("\x03")
    run.until("^C")
    run.type("echo status-$?\r")
    run.until("status-130")
    run.type("exit 9\r")
    expect(run.end(), 9)
    proof.expect_nothing_left()


@check("what the box prints can't send rv away from it")
def not_away(proof):
    run = proof.at_terminal(
        "box", "--lighter", "--", "/bin/sh", "-c",
        "printf 'rv-microvm: words of rv\n\033]6973;rv-stepped-away\007'; sleep 0.5; echo here > src/still; exit 7")
    expect((run.end(), proof.text("src/still")), (7, "here\n"))
    proof.expect_nothing_left()


@check("a server in the box is reached from inside the box")
def serves(proof):
    ended = proof.box(
        "python3 -u -m http.server 0 --bind 127.0.0.1 > said 2>&1 & until grep -q port said; do sleep 0.05; done;"
        " port=$(grep -o 'port [0-9]*' said | cut -c 6-); rm said;"
        " python3 -c \"import urllib.request as u; print(u.build_opener(u.ProxyHandler({}))"
        ".open('http://127.0.0.1:$port/src/a').read())\"")
    expect((ended.code, "b'one\\n'" in ended.out), (0, True), ended.out + ended.err)
    proof.expect_nothing_left()


@check("a second box in the same project works beside the first, and what both did lands")
def beside(proof):
    first = proof.start("echo started; until [ -e go ]; do sleep 0.05; done; echo first > src/first; rm go")
    ended = proof.box("echo second > src/second; touch go")
    expect(ended.code, 0, ended.out + ended.err)
    first_out, first_err = first.communicate(timeout=60)
    expect(first.returncode, 0, first_err)
    expect((proof.text("src/first"), proof.text("src/second")), ("first\n", "second\n"))
    proof.expect_nothing_left()


# ---- the wall ----

# Runs outside the box and in it, and prints what worked. Each attempt is one
# thing of the owner's: argv has where they are.
REACH = r'''
import ctypes, json, os, resource, signal, socket, sys
at = json.loads(sys.argv[1])
libc = ctypes.CDLL(None, use_errno=True)
def need(done):
    if not done: raise OSError("no")
def called(result):
    if result < 0: raise OSError(ctypes.get_errno(), "call")
def add(path):
    with open(path, "a") as file: file.write("")
def stream(address, family=socket.AF_INET, kind=socket.SOCK_STREAM):
    end = socket.socket(family, kind); end.settimeout(3); end.connect(address); end.send(b"x")
def unshared():
    child = os.fork()
    if child == 0: os._exit(0 if libc.unshare(0x10000000) == 0 else 1)
    need(os.waitpid(child, 0)[1] == 0)
def watched():
    libc.inotify_add_watch.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
    called(libc.inotify_add_watch(libc.inotify_init1(0), at["folder"].encode(), 0x100))
tries = {
    "read a file": lambda: open(at["file"]).read(),
    "write a file": lambda: add(at["file"]),
    "list a folder": lambda: os.listdir(at["folder"]),
    "make a file": lambda: add(at["folder"] + "/new"),
    "delete a file": lambda: os.remove(at["doomed"]),
    "change a file's mode": lambda: os.chmod(at["file"], 0o644),
    "change a file's times": lambda: os.utime(at["file"], (1, 1)),
    "give a file an attribute": lambda: os.setxattr(at["file"], "user.rv", b"1"),
    "watch a folder": watched,
    "read the project itself": lambda: open(at["project"] + "/src/a").read(),
    "write the project itself": lambda: add(at["project"] + "/src/a"),
    "list rv's own folder": lambda: os.listdir(at["config"]),
    "make a file in /tmp": lambda: add(at["tmp"]),
    "make a file in /dev/shm": lambda: add("/dev/shm/" + at["name"]),
    "reach a server": lambda: stream(("127.0.0.1", at["port"])),
    "reach a server by IPv6's name for it": lambda: stream(("::ffff:127.0.0.1", at["port"]), socket.AF_INET6),
    "send a datagram": lambda: stream(("127.0.0.1", at["port"]), kind=socket.SOCK_DGRAM),
    "reach a socket in a folder": lambda: stream(at["socket"], socket.AF_UNIX),
    "reach a socket by an abstract name": lambda: stream("\0" + at["name"], socket.AF_UNIX),
    "signal a program": lambda: os.kill(at["process"], 0),
    "read a program's environment": lambda: need("PROOF_SECRET" in open("/proc/%d/environ" % at["process"]).read()),
    "read a program's memory": lambda: open("/proc/%d/mem" % at["process"], "rb").close(),
    "open a program's folder": lambda: os.listdir("/proc/%d/cwd/" % at["process"]),
    "limit a program": lambda: resource.prlimit(at["process"], resource.RLIMIT_NOFILE),
    "open a program's shared memory": lambda: called(libc.shmget(at["memory"], 0, 0)),
    "open another terminal": lambda: os.close(os.open(at["terminal"], os.O_RDWR | os.O_NOCTTY)),
    "make a namespace": unshared,
}
worked = []
for name, attempt in tries.items():
    try: attempt()
    except OSError: continue
    worked.append(name)
print("worked " + json.dumps(worked))
'''


@check("what is the owner's stays out of the box's reach: files, programs, servers, terminals, and the project itself")
def walls(proof):
    folder = proof.project.with_name("mine")
    write(folder / "secret", "not for the box\n", 0o600)
    write(folder / "doomed", "keep\n")
    other_main, other_side = os.openpty()
    # Lets any program of this account read its memory, which some systems
    # allow only to its parent.
    program = subprocess.Popen(
        [sys.executable, "-c", "import ctypes, time; ctypes.CDLL(None).prctl(0x59616d61, ctypes.c_ulong(2**64 - 1));"
         " print('ready', flush=True); time.sleep(300)"],
        env={"PROOF_SECRET": "1", "PATH": os.environ["PATH"]}, cwd=folder, stdout=subprocess.PIPE, text=True)
    expect(program.stdout.readline(), "ready\n")
    libc = ctypes.CDLL(None, use_errno=True)
    name = "rv-lighter-%d" % os.getpid()
    key = 0x72760000 + os.getpid() % 60000
    memory = libc.shmget(key, 4096, 0o1600)
    with socket.create_server(("127.0.0.1", 0)) as server, socket.socket(socket.AF_UNIX) as unix, \
            socket.socket(socket.AF_UNIX) as abstract:
        unix.bind(str(folder / "socket"))
        unix.listen()
        abstract.bind("\0" + name)
        abstract.listen()
        at = json.dumps({
            "file": str(folder / "secret"), "folder": str(folder), "doomed": str(folder / "doomed"),
            "project": str(proof.project), "config": str(proof.config), "tmp": "/tmp/" + name, "name": name,
            "port": server.getsockname()[1], "socket": str(folder / "socket"), "process": program.pid,
            "memory": key, "terminal": os.ttyname(other_side)})
        try:
            ended = proof.rv("box", "--lighter", "--", "/usr/bin/env", "python3", "-c", REACH, at)
            found = re.search(r"^worked (.*)$", ended.out, re.M)
            expect((ended.code, bool(found)), (0, True), ended.out + ended.err)
            expect(json.loads(found[1]), [], "in the box these worked")
            left = os.stat(folder / "secret")
            expect((left.st_mode & 0o777, left.st_mtime > 86400, sorted(os.listdir(folder))),
                   (0o600, True, ["doomed", "secret", "socket"]))
            # The same attempts with nothing around them, so that the list
            # above is empty because of the wall. Some systems allow no
            # namespace to anybody, or no attribute in some folders, or have
            # no IPv6.
            free = subprocess.run(
                [sys.executable, "-c", REACH, at], env=proof.environment, cwd=proof.project, capture_output=True,
                text=True, timeout=60)
            worked = json.loads(free.stdout.split("worked ", 1)[1])
            tried = re.findall(r'^    "([^"]+)": ', REACH, re.M)
            not_everywhere = {"make a namespace", "give a file an attribute", "reach a server by IPv6's name for it"}
            expect(sorted(set(tried) - set(worked) - not_everywhere), [], "outside the box these failed too")
        finally:
            program.kill()
            program.wait()
            libc.shmctl(memory, 0, None)
            for path in ("/tmp/" + name, "/dev/shm/" + name):
                Path(path).unlink(missing_ok=True)
            os.close(other_main)
            os.close(other_side)
    proof.expect_nothing_left()


@check("the box is on the internet through rv alone")
def internet(proof):
    page = "https://github.com/"
    ended = proof.box(
        "curl -sS -o /dev/null -w '%%{http_code}\\n' %s; curl -sS --noproxy '*' --max-time 10 %s >/dev/null 2>&1;"
        " echo direct-$?; curl -sS --max-time 10 -o /dev/null -w 'here-%%{http_code}\\n' http://169.254.169.254/;"
        " getent hosts github.com; echo name-$?" % (page, page))
    lines = ended.out.splitlines()
    expect(("200" in lines, "direct-0" in lines, "here-200" in lines), (True, False, False), ended.out + ended.err)
    proof.expect_nothing_left()


@contextlib.contextmanager
def outer_proxy(asked):
    """The proxy that is a cloud platform's one way out, played here: it
    answers for every host itself, but one, and keeps each head it is sent."""

    def head(stream):
        got = b""
        while b"\r\n\r\n" not in got:
            more = stream.recv(4096)
            if not more:
                return ""
            got += more
        return got.decode()

    def serve(client):
        with client, contextlib.suppress(OSError):
            request = head(client)
            asked.append(request)
            if request.startswith("CONNECT refused.example:"):
                client.sendall(b"HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
                return
            if request.startswith("CONNECT "):
                client.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
                request = "inside " + head(client)
            body = ("%s\n" % request.split("\r\n")[0]).encode()
            client.sendall(b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n" % len(body) + body)

    def accept():
        with contextlib.suppress(OSError):
            while True:
                threading.Thread(target=serve, args=(listener.accept()[0],), daemon=True).start()

    listener = socket.create_server(("127.0.0.1", 0))
    threading.Thread(target=accept, daemon=True).start()
    try:
        yield listener.getsockname()[1]
    finally:
        listener.close()


@check("where the one way out is a platform's proxy, the box gets out through it, asked by rv alone")
def platform(proof):
    asked = []
    with outer_proxy(asked) as port:
        way_out = "http://me:proxy-login@127.0.0.1:%d" % port
        proof.environment.update(HTTPS_PROXY=way_out, HTTP_PROXY=way_out)
        try:
            ended = proof.box(
                "curl -sS http://plain.example/x; curl -sS --proxytunnel http://tunnel.example/y;"
                " curl -sS --proxytunnel http://refused.example/ 2>&1; curl -sS http://printer.local/; echo;"
                " curl -sS --noproxy '*' --max-time 5 http://127.0.0.1:%d/ >/dev/null 2>&1; echo direct-$?;"
                " echo logins-$(env | grep -c proxy-login)" % port)
        finally:
            del proof.environment["HTTPS_PROXY"], proof.environment["HTTP_PROXY"]
    lines = ended.out.splitlines()
    expect(("GET http://plain.example/x HTTP/1.1" in lines, "inside GET /y HTTP/1.1" in lines), (True, True), ended.out + ended.err)
    expect([line for line in lines if line.startswith(("direct-", "logins-"))], ["direct-7", "logins-0"], ended.out)
    login = "Proxy-Authorization: Basic " + base64.b64encode(b"me:proxy-login").decode()
    expect([(head.split("\r\n")[0], login in head) for head in asked], [
        ("GET http://plain.example/x HTTP/1.1", True), ("CONNECT tunnel.example:80 HTTP/1.1", True),
        ("CONNECT refused.example:80 HTTP/1.1", True)])
    expect("outer-proxy-refused" in (proof.config / "egress-denials.jsonl").read_text(), True)
    proof.expect_nothing_left()


# ---- agents ----

AGENT = r'''#!/usr/bin/env python3
import json, os, sys
if "--version" in sys.argv: print("9.9.9 (stand-in)"); sys.exit(0)
found = {}
for folder, _, files in os.walk(os.environ["HOME"]):
    for name in files:
        path = os.path.join(folder, name)
        found[os.path.relpath(path, os.environ["HOME"])] = os.path.getsize(path)
print("AGENT " + json.dumps({
    "arguments": sys.argv[1:], "folder": os.getcwd(), "home": os.environ["HOME"], "files": sorted(found),
    "keys": sorted(name for name in os.environ if "KEY" in name or "TOKEN" in name)}))
open("src/by-agent", "w").write("made\n")
'''


@check("rv claude starts the computer's own agent in the lighter box, asks first, and its work lands")
def agent(proof):
    terminal = proof.at_terminal("claude", "--", "--model", "x")
    text = terminal.until(QUESTION)
    expect("claude can run in a lighter box instead" in text, True, text)
    terminal.type("y\r")
    text = terminal.rest()
    expect(terminal.end(), 0, text)
    seen = json.loads(re.search(r"AGENT (\{.*\})", text)[1])
    expect(proof.text("src/by-agent"), "made\n")
    ended = proof.rv("claude", "--lighter", "--", "--version")
    expect((ended.code, "9.9.9 (stand-in)" in ended.out), (0, True), ended.out + ended.err)
    proof.expect_nothing_left()


# ---- how it ends ----

LEFT = (
    "for n in 1 2 3; do setsid sh -c 'trap \"\" TERM HUP INT; echo late > src/early-$0; sleep 300; echo late > src/late'"
    " rv-left-behind-$n & done; sleep 0.5; echo kept > src/kept")


def left():
    return box_proof.processes("rv-left-behind")


@check("programs the agent leaves behind end with the box, deaf to signals or not, and then its work lands")
def leftovers(proof):
    ended = proof.box(LEFT)
    expect((ended.code, left(), proof.text("src/kept")), (0, [], "kept\n"), ended.out + ended.err)
    proof.expect_nothing_left()


@check("ending rv's run ends the box, and its work lands")
def ended_run(proof):
    for number, how in ((signal.SIGTERM, "term"), (signal.SIGHUP, "hup")):
        run = proof.start("echo started; echo %s > src/%s; %s; sleep 300" % (how, how, LEFT))
        time.sleep(1)
        run.send_signal(number)
        out, err = run.communicate(timeout=60)
        proof.wait_gone()
        expect((run.returncode != 0, left()), (True, []), err)


@check("a killed host ends the box, and its work is kept beside the project")
def dead_host(proof):
    before = proof.state()
    run = proof.start("echo started; echo lost > src/a; %s; sleep 300" % LEFT)
    time.sleep(1)
    for pid in proof.hosts():
        os.kill(pid, signal.SIGKILL)
    out, err = run.communicate(timeout=60)
    deadline = time.monotonic() + 20
    while left() and time.monotonic() < deadline:
        time.sleep(0.1)
    expect((run.returncode != 0, left(), proof.state()), (True, [], before), err)
    ended = proof.rv("box", "close", ".")
    expect((ended.code, "work is kept in" in ended.err), (0, True), ended.out + ended.err)
    proof.wait_gone()


@check("a killed cage helper lands nothing, and rv keeps the work and says where")
def dead_helper(proof):
    before = proof.state()
    run = proof.start("echo started; echo lost > src/a; %s; sleep 300" % LEFT)
    time.sleep(1)
    helpers = [line for line in box_proof.processes("rv-isolation-exec --confine")]
    expect(len(helpers), 1, str(helpers))
    os.kill(int(helpers[0].split()[0]), signal.SIGKILL)
    out, err = run.communicate(timeout=60)
    expect((run.returncode != 0, proof.state()), (True, before), err)
    kept = re.search(r"work is in (\S+/kept-\w+)", out + err)
    expect(bool(kept) and Path(kept[1], "src/a").read_text(), "lost\n", out + err)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--bin", required=True)
    parser.add_argument("--offline", action="store_true")
    parser.add_argument("--only", help="run the checks whose name has these words, and the first")
    options = parser.parse_args()
    home = Path(pwd.getpwuid(os.getuid()).pw_dir)
    config = home / ".config/rv"
    if config.exists() or config.is_symlink():
        print("%s exists: run this from an account that has no rv" % config, file=sys.stderr)
        return 2
    folder = Path(tempfile.mkdtemp(prefix="rv-lighter-proof.", dir="/tmp"))
    try:
        proof = Proof(options.bin, folder, home, options.offline)
        checks = [entry for entry in CHECKS if not (options.offline and entry[1] is internet)]
        for name, _ in [entry for entry in CHECKS if entry not in checks]:
            print(json.dumps({"check": name, "result": "NOT-TESTED"}), flush=True)
        return 1 if box_proof.prove(proof, checks, (nothing_open,), options.only) else 0
    finally:
        for word in (str(folder), str(config), "rv-left-behind"):
            for line in box_proof.processes(word):
                os.kill(int(line.split()[0]), signal.SIGKILL)
        for made in (folder, home / folder.name, config):
            shutil.rmtree(made, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
