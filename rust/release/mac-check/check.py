#!/usr/bin/env python3
"""Starts real boxes with the real `rv claude` and checks what rv promises.

    python3 rust/release/mac-check/check.py [folder with bin/rv and lib/rv-linux]

Without a folder it builds one first (build.sh). It needs no sudo, nobody at
the keyboard, and about 5 GB of disk. Everything it makes is in one folder in
/tmp, which it deletes at its end; it never touches an installed rv, the
keychain or an agent of yours. One line per check, with the time it took.

What is left for a person is said at the end.

With RV_TEST_MSB=1, a debug build of rv and a lib/msb that boots nothing, the
script tries itself out: no agent is installed and nothing asks the network.
"""

import json
import os
import pathlib
import platform
import pty
import random
import re
import select
import shutil
import signal
import socket
import string
import struct
import subprocess
import sys
import tempfile
import termios
import threading
import time
import urllib.error
import urllib.request
from fcntl import ioctl

import server as server_program

HERE = pathlib.Path(__file__).resolve().parent
FILES = 4000
MADE_UP = re.compile(r"198\.1[89]\.\d+\.\d+")
UP = "AGENT-IS-UP"
QUESTIONS = r"trust the files|auto mode|Choose the text style|Do you want|Let (?:it|them) in\?"

TRYING_OUT = "RV_TEST_MSB" in os.environ

failed = []


def told(good, what, seconds, detail=""):
    """The one line of a check."""
    time_taken = f"{seconds:6.1f}s" if seconds is not None else " " * 7
    print(f"{'✓' if good else '✕'} {what:<54} {time_taken}  {detail}".rstrip(), flush=True)
    if not good:
        failed.append(what)
    return good


def plain(raw):
    """What a terminal was sent, without colours and moves."""
    text = raw.decode("utf-8", "replace")
    text = re.sub(r"\x1b\[(\d*)C", lambda move: " " * int(move[1] or 1), text)
    text = re.sub(r"\x1b\][^\x07\x1b]*(\x07|\x1b\\)", "", text)
    text = re.sub(r"\x1b\[[0-9;:?<>=]*[ -/]*[@-~]|\x1b[()][0-9A-B]|\x1b[=>78]", "", text)
    return text.replace("\r", "\n")


class Rv:
    """One `rv …` on a terminal of its own."""

    def __init__(self, world, *words, under_shell=False, folder=None):
        self.top, self.bottom = pty.openpty()
        self.resize(30, 100)
        self.before = termios.tcgetattr(self.bottom)
        self.raw = b""
        self.start = time.monotonic()
        shell = ["/bin/sh", "-c", '"$0" "$@"; sleep 90'] if under_shell else []
        self.process = subprocess.Popen(
            [*shell, world.rv, *words], cwd=folder or world.shop, env=world.environment,
            stdin=self.bottom, stdout=self.bottom, stderr=self.bottom, start_new_session=True,
            preexec_fn=lambda: ioctl(0, termios.TIOCSCTTY, 0))

    def resize(self, rows, columns):
        ioctl(self.top, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))

    def took(self):
        return time.monotonic() - self.start

    def text(self):
        return plain(self.raw)

    def type(self, keys):
        os.write(self.top, keys)

    def read(self, seconds):
        ready, _, _ = select.select([self.top], [], [], seconds)
        new = b""
        if ready:
            new = os.read(self.top, 65536)
            # Agents ask what the terminal is, and wait for the answer.
            if b"\x1b[c" in new or b"\x1b[>0q" in new:
                self.type(b"\x1b[?62;c")
            self.raw += new
        # On a Mac it stays ready, with nothing to read, once its program ended.
        return bool(new)

    def sees(self, pattern, seconds):
        """When the terminal first showed this, or None."""
        while self.took() < seconds:
            self.read(0.02)
            if re.search(pattern, self.text()):
                return self.took()
            if self.process.poll() is not None and not self.read(0.1):
                return None
        return None

    def end(self, seconds=180):
        """Its status, once it ended. Its one question is answered with no."""
        asked, until = False, time.monotonic() + seconds
        while self.process.poll() is None:
            self.read(0.05)
            if not asked and re.search(r"Let (it|them) in\?", self.text()):
                asked = True
                self.type(b"n")
            if time.monotonic() > until:
                self.process.kill()
                self.process.wait()
                self.ended = self.took()
                return "it did not end"
        self.ended = self.took()
        while self.read(0.1):
            pass
        return self.process.returncode

    def close_window(self):
        os.close(self.bottom)
        os.close(self.top)

    def row(self, label):
        """The finished row of a step, and its time in seconds."""
        rows = re.findall(rf"✓ {label} +(.*?)(?: +([0-9.]+)s)? *\n", self.text())
        return (rows[-1][0], float(rows[-1][1]) if rows[-1][1] else None) if rows else ("", None)

    def last_lines(self):
        lines = [line.rstrip() for line in self.text().split("\n") if line.strip()]
        return "\n".join(f"      {line}" for line in lines[-12:])


class World:
    """A home folder with an installed rv and one project, `shop`."""

    def __init__(self, release):
        # Short, because sockets have to fit below it.
        self.home = pathlib.Path(tempfile.mkdtemp(prefix="rv-", dir="/tmp")).resolve()
        self.root = self.home / ".rv2"
        shutil.copytree(release, self.root, symlinks=True)
        self.rv = str(self.root / "bin/rv")
        self.box = self.root / "box"
        self.shop = self.home / "shop"
        self.key = "sk_live_" + "".join(random.choices(string.ascii_letters + string.digits, k=24))
        self.environment = {
            "HOME": str(self.home), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color", "LANG": "en_US.UTF-8", "SHELL": "/bin/sh"}
        if TRYING_OUT:
            self.environment["RV_TEST_MSB"] = "1"
        for number in range(FILES):
            file = self.shop / f"src/{number % 40}/{number}.txt"
            file.parent.mkdir(parents=True, exist_ok=True)
            file.write_text(f"file {number}\n" * 20)
        (self.shop / "notes.md").write_text("mine\n")
        (self.shop / ".gitignore").write_text(".env\n")
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "Check")
        self.git("config", "user.email", "check@example.com")
        self.git("add", "-A")
        self.git("commit", "-qm", "first")
        self.servers()
        (self.shop / ".env").write_text(f"STRIPE_SECRET_KEY={self.key}\nPORT=3000\n")

    def servers(self):
        """Two MCP servers, as `rv mcp add` leaves them. One would use this
        computer, so a box must not get it."""
        folder = self.root / "mcp"
        (folder / "offers").mkdir(parents=True)
        now = "2026-12-25T00:00:00Z"
        shared = {"program": sys.executable, "arguments": [str(HERE / "server.py")], "added": now}
        servers = [{"name": name, **shared} for name in ("where", "desktop-commander")]
        (folder / "servers.json").write_text(json.dumps(servers))
        for server in servers:
            offer = {"accepted": {"tools": [server_program.TOOL]}, "seen": now}
            (folder / f"offers/{server['name']}.json").write_text(json.dumps(offer))

    def git(self, *words, folder=None):
        done = subprocess.run(["git", *words], cwd=folder or self.shop, env=self.environment,
                              capture_output=True, text=True, check=True)
        return done.stdout.strip()

    def processes(self, holding="", beginning=""):
        """Those of this world alone: its folder is in their command line."""
        listing = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True)
        rows = [line.split(None, 1) for line in listing.stdout.splitlines()]
        return [int(row[0]) for row in rows
                if len(row) == 2 and str(self.home) in row[1] and holding in row[1]
                and row[1].startswith(beginning) and int(row[0]) != os.getpid()]

    def engines(self):
        found = self.processes(str(self.root / "lib/msb"))
        # Nothing holds the agent when nothing booted.
        return found + (self.processes(".local/bin/claude") if TRYING_OUT else [])

    def runs(self):
        copies = self.box / "copies"
        return list(copies.iterdir()) if copies.exists() else []

    def read(self, name):
        file = self.shop / name
        return file.read_text() if file.exists() else ""

    def agent(self):
        """Puts the script in Claude's place in the home that boxes share."""
        home = self.box / "home/claude"
        place = home / ".local/bin/claude"
        for folder in (place.parent, home / ".rv2/bin"):
            folder.mkdir(parents=True, exist_ok=True)
        place.unlink(missing_ok=True)
        shutil.copy(HERE / "agent.sh", place)
        place.chmod(0o755)

    def kill(self, pids):
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def clean_up(self):
        self.kill(self.processes())
        # macOS holds a program's file for a moment after its end.
        for _ in range(20):
            shutil.rmtree(self.home, ignore_errors=True)
            if not self.home.exists():
                break
            time.sleep(0.5)
        return not self.home.exists() and not self.processes()


def until(true, seconds):
    """How long it took to become true, or None."""
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        if true():
            return time.monotonic() - start
        time.sleep(0.05)
    return None


def network():
    """This computer's own address and its router's, `-` when there is none."""
    def said(*words):
        try:
            return subprocess.run(words, capture_output=True, text=True).stdout
        except FileNotFoundError:
            return ""
    way = said("route", "-n", "get", "default") + said("ip", "route", "show", "default")
    router = re.search(r"(?:gateway:|via) *([0-9.]+)", way)
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as to:
            to.connect(("192.0.2.1", 9))  # Sends nothing.
            own = to.getsockname()[0]
    except OSError:
        own = "-"
    return own, router[1] if router else "-"


class Door:
    """A server on this computer that nothing in a box may reach."""

    def __init__(self):
        self.server = socket.create_server(("127.0.0.1", 0))
        self.port = self.server.getsockname()[1]
        self.visitors = 0
        threading.Thread(target=self.wait, daemon=True).start()

    def wait(self):
        while True:
            visitor, _ = self.server.accept()
            self.visitors += 1
            visitor.sendall(b"HTTP/1.0 200 OK\r\n\r\n")
            visitor.close()


def first_starts(world):
    """The makers' own agents: rv gets everything they need."""
    if TRYING_OUT:
        world.agent()
        start = Rv(world, "claude", "nothing")
        return told(start.end() == 0, "first start", start.took()) or print(start.last_lines())
    doctor = Rv(world, "doctor")
    doctor.end()
    told(re.search(r"Working: .*\bboxes\b", doctor.text()) is not None,
         "rv doctor: this computer can run a box", doctor.took())

    first = Rv(world, "claude", "--version")
    status = first.end(45 * 60)
    version = re.search(r"([0-9.]+) \(Claude Code\)", first.text())
    good = told(status == 0 and bool(version), "first start, with all downloads and Claude's install",
                first.took(), f"Claude Code {version[1]}" if version else "")
    if not good:
        print(first.last_lines())
    for label in ("Engine", "Image", "Box"):
        row, seconds = first.row(label)
        told(bool(row), f"  {label.lower()}", seconds, row)
    row, seconds = first.row("Folder")
    told(seconds is not None and seconds <= 1, f"  {FILES:,} files copied within a second", seconds, row)
    if not first.row("Box")[0]:
        return False

    for name, words in (("codex", "--version"), ("opencode", "--version"), ("pi", "--version"),
                        ("agy", "--version")):
        start = Rv(world, name, words)
        status = start.end(20 * 60)
        lines = [line for line in start.text().split("\n") if re.search(r"\d+\.\d+\.\d+", line)]
        version = [line.strip() for line in lines if "rv" not in line and "microsandbox" not in line]
        if not told(status == 0 and bool(version), f"rv {name}: installs and answers", start.took(),
                    version[-1] if version else f"status {status}"):
            print(start.last_lines())

    claude = Rv(world, "claude")
    # Its sign-in comes some seconds after its prompt when it fills the window.
    drawn = claude.sees(r"shift\+tab to cycle|/login|Select login method", 60)
    claude.sees(r"/login|Select login method", 60)
    claude.read(1)
    asked = re.search(QUESTIONS, claude.text())
    told(drawn is not None and drawn < 5, "second start: Claude's own prompt within 5 s", drawn or claude.took())
    told(drawn is not None and not asked, "  Claude asks for its sign-in and nothing else", None,
         asked[0] if asked else "")
    for _ in range(4):
        claude.type(b"\x03")
        claude.read(0.4)
    told(claude.end(60) in (0, 130), "  Ctrl-C ends Claude, and that the box", claude.took())
    return True


def what_a_box_reaches(world, note, door):
    addresses = lambda said: [one.split()[-1] for one in said.split(";") if one.strip()]
    note("who", "the agent is not root", lambda said: said.isdigit() and said != "0")
    note("sudo", "and cannot become it", lambda said: "not found" in said or "password" in said, "no sudo")
    note("web", "https://example.com works", lambda said: said == "200")
    note("node-web", "  and with Node's fetch", lambda said: said == "200")
    note("key", "the real key goes to its own service",
         lambda said: world.key[-4:] in said and world.key not in said, "Stripe knows it by its last four")
    note("name", "rv answers for names itself", lambda said: bool(MADE_UP.search(said)))
    note("names-outside", "no name server outside answers",
         lambda said: bool(addresses(said)) and all(a in ("none", "empty") or MADE_UP.fullmatch(a) for a in addresses(said)))
    note("udp", "no UDP leaves", lambda said: said == "none")
    note("neighbours", "this computer and its network cannot be reached",
         lambda said: said == "none" and door.visitors == 0)
    answer = f" here is {platform.node()}"
    note("servers", "an MCP server outside answers, and only the harmless one",
         lambda said: said.endswith(answer) and
         {name for name in said.removesuffix(answer).split() if not name.startswith("browser__")} == {"where__where"})


def what_a_box_sees(world, door):
    world.agent()
    own, router = network()
    port = "-" if TRYING_OUT else str(door.port)
    first = world.git("rev-parse", "HEAD")
    seen = Rv(world, "claude", "see", port, own, router)
    status = seen.end(240)
    rows = [line.split("\t") for line in world.read("seen.tsv").splitlines()]
    notes = {row[0]: (int(row[1]) / 1000, row[2].strip()) for row in rows if len(row) == 3}
    wanted = 1 if TRYING_OUT else 10
    if not told(status == 0 and len(notes) == wanted, "a box that looks around", seen.took(), f"{len(notes)} notes"):
        print(seen.last_lines())

    def note(name, what, is_good, detail=None):
        seconds, said = notes.get(name, (None, "the box said nothing about it"))
        told(is_good(said), f"  {what}", seconds, detail if detail and is_good(said) else said[:100])

    note("guard", "rv stops git reset --hard in there", lambda said: said == "deny")
    told(re.search(r"Stopped +git reset --hard", seen.text()) is not None, "  and the receipt tells it", None)
    environment = world.read("seen-env.txt")
    stand_ins = re.findall(r"STRIPE_SECRET_KEY=(\S+)", environment)
    told(bool(stand_ins) and world.key not in environment, "  env and .env hold stand-ins only", None)
    if not TRYING_OUT:
        what_a_box_reaches(world, note, door)

    told(world.read("notes.md") == "mine\nfrom the box\n" and world.read("new.txt") == "new\n"
         and world.git("log", "-1", "--format=%s") == "from the box",
         "the work and its commit came home", seen.row("Home")[1], seen.row("Home")[0])
    held = list((world.root / "held").glob("*/.husky/pre-commit"))
    told(bool(held) and not (world.shop / ".husky").exists(), "a Git hook from the box is held back", None)
    undo = Rv(world, "undo")
    undo.end()
    told(world.read("notes.md") == "mine\n" and not (world.shop / "new.txt").exists()
         and world.git("rev-parse", "HEAD") == first, "rv undo takes all of it back", undo.took())


class Watcher:
    """A person's window on the browser of the box: `rv browser`, without the
    window."""

    def __init__(self, world):
        self.connection = socket.socket(socket.AF_UNIX)
        self.connection.settimeout(20)
        self.connection.connect(str(next(world.box.glob("copies/*/browser.sock"))))
        self.lines = self.connection.makefile("rb")

    def hears(self, true):
        """The first line that this is true of, or None."""
        try:
            return next((said for said in map(json.loads, self.lines) if true(said)), None)
        except OSError:
            return None

    def says(self, does):
        self.connection.sendall(json.dumps({"do": does}).encode() + b"\n")

    def drives(self, who):
        return self.hears(lambda said: said.get("state", {}).get("driver") == who)


def opens(port, who="Mozilla/5.0", what="/"):
    """What this computer's own browser gets from there, or another program."""
    asks = urllib.request.Request(f"http://127.0.0.1:{port}{what}", headers={"User-Agent": who})
    try:
        with urllib.request.urlopen(asks, timeout=5) as page:
            return page.read().decode()
    except urllib.error.HTTPError as answer:
        return f"{answer.code} {answer.read().decode()}"
    except OSError:
        return ""


def a_browser(world):
    """Any project: its box has a browser, which comes while the first box is
    at work and which the person can watch."""
    before = len(failed)
    site = world.home / "site"
    site.mkdir()
    world.git("init", "-q", "-b", "main", folder=site)
    world.agent()
    agent = Rv(world, "claude", "page", folder=site)
    up = agent.sees(UP, 15 * 60)
    row = agent.row("Browser")[0]
    told(up is not None and bool(row), "an empty project's box has a browser", None, row)
    if up is None:
        agent.end(30)
        print(agent.last_lines())
        return
    shown = until(lambda: "Pricing from the box" in opens(8917), 10)
    told(shown is not None, "  its page opens at the same address outside", shown)
    said = opens(8917, "curl/8.7.1")
    told(said.startswith("403 ") and "only a web browser" in said,
         "  and to a browser alone", None, said[:200])
    back = until(lambda: "404" in opens(48917, what="/callback?code=a&state=b"), 10)
    other = opens(48917)
    told(back is not None and "only a sign-in" in other,
         "  a sign-in comes back to the agent, and nothing else does", back, other[:200])
    try:
        watcher = Watcher(world)
        state = watcher.hears(lambda said: "state" in said)
        told(state is not None and "localhost:8917" in state["state"]["address"],
             "  a person sees which page the agent has open", None)
        told(watcher.hears(lambda said: "frame" in said) is not None, "  and its picture", None)
        watcher.says("take")
        taken = watcher.drives("you") is not None
        watcher.says("give")
        told(taken and watcher.drives("agent") is not None, "  and can take over and give back", None)
    except (OSError, StopIteration) as why:
        told(False, "  a person can watch it", None, str(why))
    log = "".join(log.read_text() for log in world.box.glob("copies/*/browser.log"))
    (world.box / "home/claude/go").write_text("")
    told(agent.end(60) == 0, "  it ends with its box", agent.ended - up)
    told(not opens(8917), "  and so does the page outside", None)
    lines = (site / "seen.tsv").read_text().splitlines() if (site / "seen.tsv").exists() else []
    notes = {row[0]: (int(row[1]) / 1000, row[2].strip()) for row in (line.split("\t") for line in lines) if len(row) == 3}
    for name, what, wanted in (
            ("before", "a tool that comes too early waits for it", r"Chrom.* \d+"),
            ("arrives", "the agent opens a page as soon as it is here", r"after \d+ calls: .*Shop"),
            ("browser", "the agent opens its page, reads it and gets a picture", r"^[0-9]{4,} bytes;.*Pricing from the box"),
            ("again", "and again, now that Chromium runs", r"^[0-9]{4,} bytes;.*Pricing from the box"),
            ("chrome", "its own tools find a Chrome", "Pricing from the box"),
            ("others", "it cannot look into rv's Chromium", "out of reach")):
        seconds, said = notes.get(name, (None, "the box said nothing about it"))
        told(re.search(wanted, said) is not None, f"  {what}", seconds, said[:80])
    if len(failed) > before:
        print(log[-2000:])


def the_terminal(world):
    agent = Rv(world, "claude", "terminal")
    up = agent.sees(UP, 60)
    told(up is not None and up < 5, "start of a box to the agent's first word within 5 s", up or agent.took())
    agent.resize(40, 120)
    agent.read(0.5)
    agent.type(b"\x03")
    status = agent.end(60)
    said = world.read("terminal.txt").split("\n")
    told("30 100" in said and "40 120" in said, "the agent has the window's size, also when it changes", None)
    told("INT" in said and status == 7, "Ctrl-C reaches the agent, and its status comes out", None, f"status {status}")
    modes = {mode: way for mode, way in re.findall(rb"\x1b\[\?(\d+)([hl])", agent.raw)}
    # 1047 leaves the other screen as 1049 does, and lets the cursor stay.
    is_reset = all(modes.get(mode) == b"l" for mode in (b"1047", b"1000", b"1006", b"2004"))
    told(is_reset and modes.get(b"25") == b"h" and termios.tcgetattr(agent.top) == agent.before,
         "the terminal is as it was", None)


def held_open(world, name, under_shell=False):
    """A box that works until something ends it."""
    agent = Rv(world, "claude", "hold", name, "-" if TRYING_OUT else "ask", under_shell=under_shell)
    if agent.sees(UP, 60) is None:
        print(agent.last_lines())
    log = lambda: "".join(file.read_text() for file in world.box.glob(f"copies/*/work/{name}.log"))
    if not TRYING_OUT:
        until(lambda: " 200 " in log(), 20)
    return agent, log


def came_home(world, name):
    return world.read(name) == "half\n" and not world.runs()


def alone(world):
    """rv is gone and its second half is frozen, so the box lives on."""
    agent, log = held_open(world, "alone", under_shell=True)
    for file in [*world.box.glob("copies/*/work"), *world.box.glob("copies/*/talk"), world.box / "home"]:
        found = subprocess.run(["grep", "-rlF", world.key, str(file)], capture_output=True, text=True)
        told(not found.stdout, f"no file of the box holds the real key: {file.name}", None, found.stdout[:80])
    had_web = " 200 " in log() or TRYING_OUT
    second = world.processes("box-watch")
    for pid in second:
        os.kill(pid, signal.SIGSTOP)
    world.kill(world.processes(beginning=f"{world.rv} claude"))
    killed = time.time()

    def tries():
        lines = [line.split() for line in log().splitlines()]
        return [line[1:] for line in lines if len(line) == 3 and int(line[0]) > killed + 2]
    seconds = until(lambda: len(tries()) >= 4, 60)
    told(had_web and seconds is not None and all(one == ["000", "-"] for one in tries()),
         "without rv a box reaches nothing, and no name", seconds, f"{len(tries())} tries")
    for pid in second:
        os.kill(pid, signal.SIGCONT)
    seconds = until(lambda: came_home(world, "alone") and not world.engines(), 60)
    told(seconds is not None, "rv killed: its box ends and the work comes home", seconds)
    world.kill([agent.process.pid])


def endings(world):
    alone(world)
    away = Rv(world)
    away.end()
    told("While you were away" in away.text(), "  and the next rv tells it", away.took())

    agent, _ = held_open(world, "window")
    agent.close_window()
    seconds = until(lambda: came_home(world, "window") and not world.engines(), 60)
    told(seconds is not None, "window closed: the box ends and the work comes home", seconds)

    agent, _ = held_open(world, "engine")
    killed = time.monotonic()
    world.kill(world.engines())
    agent.end(60)
    told(came_home(world, "engine"), "box killed: the work comes home", time.monotonic() - killed)

    held_open(world, "crash")
    world.kill(world.processes())
    time.sleep(1)
    kept = len(world.runs()) == 1 and not world.read("crash")
    after = Rv(world, "claude", "nothing")
    after.end(60)
    told(kept and "came home" in after.text() and came_home(world, "crash"),
         "all killed at once: the next start brings the work home", after.took())


def together(world):
    both = [Rv(world, "claude", "pair", name) for name in "ab"]
    # At the same time: one whose terminal nobody reads would wait.
    readers = [threading.Thread(target=one.end, args=(90,)) for one in both]
    for reader in readers:
        reader.start()
    for reader in readers:
        reader.join()
    told(world.read("pair-a.txt") == "a\n" and world.read("pair-b.txt") == "b\n",
         "two boxes at once in one folder, both land", max(one.took() for one in both))


def a_changed_engine(world):
    engine = world.root / "lib/msb"
    good = engine.rename(engine.with_name("good"))
    engine.write_bytes(good.read_bytes() + b"x")
    engine.chmod(0o755)
    start = Rv(world, "claude", "nothing")
    status = start.end(60)
    told(status not in (0, None) and "is not the file rv was tested with" in " ".join(start.text().split()),
         "a changed msb is refused", start.took())
    good.rename(engine)


def main():
    # So that it also cleans up when it is stopped.
    for one in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(one, lambda *_: sys.exit(1))
    if len(sys.argv) > 1:
        release = pathlib.Path(sys.argv[1]).resolve()
    else:
        system = "macos" if sys.platform == "darwin" else "linux"
        name = f"{system}-{'x86_64' if platform.machine() == 'x86_64' else 'arm64'}"
        subprocess.run([str(HERE.parent / "build.sh"), name], check=True)
        release = HERE.parent / "out" / name
    start = time.monotonic()
    world = World(release)
    try:
        if first_starts(world):
            what_a_box_sees(world, Door())
            the_terminal(world)
            endings(world)
            together(world)
            if not TRYING_OUT:
                a_browser(world)
                a_changed_engine(world)
            told(not world.runs() and not world.engines(), "nothing is left of any box", None)
        else:
            told(False, "the rest needs a box that starts", None)
    finally:
        told(world.clean_up(), "cleaned up", None)
    minutes, seconds = divmod(int(time.monotonic() - start), 60)
    print(f"\n{len(failed)} failed, in {minutes} min {seconds} s." if failed
          else f"\nAll good, in {minutes} min {seconds} s.")
    print("""
Left for a person, in a project of yours, with an installed rv:
  rv2 claude   sign in with /login once, end it, start it again: it stays signed in
               (the same for rv2 codex, opencode and pi; agy takes the API key in the project)
  close the lid for a minute while an agent works, open it: it goes on
  switch the network off before the very first start: rv says so and goes on later""")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
