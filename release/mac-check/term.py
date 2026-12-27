#!/usr/bin/env python3
"""Takes pictures of rv term in the Mac's own Terminal, dark and light.

    term.py RV FOLDER            RV is the program, FOLDER gets the pictures
    term.py --text RV            the same screens as text, without a window

Everything happens in a home folder that goes away. Its day is made up: rv
judges the commands, and the lines about older ones get an older time. No box
starts. rv only sees the folders and the lock that a box would have.
"""
import datetime, fcntl, glob, json, os, pty, select, shutil, struct, subprocess, sys
import tempfile, termios, time, tty

import look

COMMAND = "rv"
SIZES = [(132, 34), (80, 24), (46, 34)]
ASKED = "Which way should the blog keep its drafts?"
ANSWER = """## Keep them in a folder

Drafts work best as **plain files** in `drafts/`. Both ways pass the tests.

| Way | Speed | Files |
| --- | --- | --- |
| A folder | 12 ms | 3 |
| A database | 40 ms | 9 |

1. Move the two drafts there.
2. Leave them out of the build:

```ts
const drafts = files.filter((file) => file.startsWith("drafts/"));
```

- *Later:* a date in each name.
- The old folder can go.

Should I move the drafts now?"""
PROFILES = {"dark": "Pro", "light": "Basic"}
# Keys, `=name` for a picture, `~2` to wait, and `+` when the agents go on.
STORY = ["=1-live", "+", "=2-stop", "UP", "=3-picked", "ENTER", "=4-page", "ESC", "\t", "=5-log",
         "DOWN", "DOWN", "=6-log-picked", "RIGHT", "=7-stops", "RIGHT", "=8-back", "u", "=9-undo",
         "ENTER", "=10-putting", "~3", "=10-undone", "LEFT", "LEFT", "/", "m", "o", "n", "e",
         "y", "=11-find", "ESC", "?", "=12-help", "ESC", "\t", "n", "=13-new", "ESC",
         "+", "~2", "=14-asks", "LEFT", "LEFT", "UP", "UP", "UP", "ENTER", "=15-answer", "DOWN", "DOWN", "DOWN", "=15-further",
         "ENTER", "=16-its-steps", "q"]
KEYS = {**look.KEYS, "RIGHT": b"\x1b[C", "LEFT": b"\x1b[D"}


class Day:
    """A home in which agents worked today, and two still do."""

    def __init__(self, home, rv):
        self.home, self.env, self.number = home, look.around(home), 0
        self.went_on = False
        self.data, self.now = f"{home}/.rv", datetime.datetime.now(datetime.timezone.utc)
        for folder in [".rv/bin", ".rv/log", ".local/bin", ".claude"]:
            os.makedirs(f"{home}/{folder}")
        shutil.copy2(rv, f"{self.data}/bin/rv")
        os.symlink(f"{self.data}/bin/rv", f"{home}/.local/bin/{COMMAND}")
        for name in ["shop", "api", "blog"]:
            self.project(name)
        self.run("shop", f"{self.data}/bin/rv", "setup")
        self.older()
        self.box = self.starts_box()

    def run(self, project, *words, text=None):
        return subprocess.run(words, cwd=f"{self.home}/{project}", env=self.env, text=True,
                              input=text, capture_output=True)

    def project(self, name):
        files = {"src/api.ts": 9, "src/cart.ts": 20, "src/money.ts": 3, "package.json": 1}
        files.update({f"dist/old/{n}.js": 1 for n in range(14)})
        files.update({f"node_modules/.cache/{n}": 1 for n in range(310)})
        write(f"{self.home}/{name}", files)
        for words in ["init -q -b main", "config user.name t", "config user.email t@example.com",
                      "add src package.json", "commit -qm one"]:
            self.run(name, "git", *words.split())

    def asks(self, project, command, host="codex", ago=0, session="s", tool="Bash"):
        """An agent right on this computer asks rv, some seconds ago."""
        given = {"file_path": command} if tool == "Write" else {"command": command}
        call = {"hook_event_name": "PreToolUse", "session_id": session, "tool_name": tool,
                "cwd": f"{self.home}/{project}", "tool_input": given}
        self.run(project, f"{self.data}/bin/rv", "hook", host, text=json.dumps(call))
        return self.moved(ago) if ago else None

    def moved(self, ago):
        """Gives the newest line an older time, and the copy it names."""
        file = sorted(glob.glob(f"{self.data}/log/*.jsonl"))[-1]
        with open(file) as lines:
            *before, last = lines.read().splitlines()
        line = json.loads(last)
        line["at"] = self.at(ago)
        with open(file, "w") as lines:
            lines.write("\n".join([*before, json.dumps(line)]) + "\n")
        if line.get("kept"):
            self.copy(line["kept"], at=line["at"])
        return line

    def copy(self, name, **more):
        file = f"{self.data}/undo/{name}/copy.json"
        with open(file) as one:
            copy = json.load(one)
        with open(file, "w") as one:
            json.dump({**copy, **more}, one)

    def at(self, ago):
        then = self.now - datetime.timedelta(seconds=ago)
        return then.isoformat().replace("+00:00", "Z")

    def line(self, host, project, ago, folder=None, **event):
        """A line as rv writes it."""
        self.number += 1
        line = {"id": f"mac{self.number:04}", "at": self.at(ago), "host": host,
                "cwd": f"{self.home}/{project}", **event}
        with open(f"{folder or self.data}/log/{self.now:%Y-%m}.jsonl", "a") as file:
            file.write(json.dumps(line) + "\n")

    def did(self, host, project, kind, what, ago, **more):
        self.line(host, project, ago, event="judged", kind=kind, what=what, stopped=False,
                  micros=900, **more)

    def older(self):
        day = [("claude", "~/blog", 86000, 80600), ("claude", "~/api", 19400, 19100)]
        for host, project, start, end in day:
            name = project[2:]
            steps = [("write", f"{self.home}/{name}/theme/base.css")] * 6 + [("shell", "df -h")] * 3
            steps += [("shell", "du -sh node_modules/*")] * 9
            for number, (kind, what) in enumerate(steps):
                ago = start - (start - end) * number // len(steps)
                self.did(host, name, kind, what, ago, session=f"{name}{start}")
        self.asks("api", "rm -rf ~", "claude", 19150, "api19400")
        self.asks("api", "rm -rf node_modules/.cache", "claude", 19120, "api19400")
        self.came_home()
        steps = [("shell", "git status"), ("shell", "ls dist"), ("shell", 'rg "dist/old" -l'),
                 ("write", f"{self.home}/api/src/routes.ts"), ("shell", "npm run build"),
                 ("shell", "git diff --stat"), ("shell", "npm test")]
        for number, (kind, what) in enumerate(steps):
            self.did("codex", "api", kind, what, 290 - 40 * number, session="s")

    def came_home(self):
        """A box that ended this morning."""
        files = [("src/checkout.ts", 118, 0), ("src/api.ts", 12, 3), ("src/money.ts", 34, 0),
                 ("src/routes.ts", 4, 1), ("src/cart.css", 22, 5), ("README.md", 6, 0)]
        write(f"{self.home}/shop", {"old/" + name: 2 for name, *_ in files})
        line = self.asks("shop", "rm -rf old", "claude", 10920)
        self.copy(line["kept"], command="rv claude")
        file = sorted(glob.glob(f"{self.data}/log/*.jsonl"))[-1]
        with open(file) as lines:
            before = lines.read().splitlines()[:-1]
        with open(file, "w") as lines:
            lines.write("\n".join(before) + "\n")
        changed = [{"path": path, "added": new, "removed": gone} for path, new, gone in files]
        self.line("claude", "shop", 10920, in_box="boxold", event="brought-home",
                  files=len(files), kept=line["kept"], changed=changed)
        self.line("claude", "shop", 10919, in_box="boxold", event="box-ended",
                  began=self.at(12600))
        inside = self.inside()
        for number, what in enumerate(["npm test -- checkout"] * 6 + ["git diff"] * 4):
            self.did("claude", "shop", "shell", what, 12500 - 90 * number, folder=inside,
                     in_box="boxold")

    def inside(self):
        folder = f"{self.data}/box/home/claude/.rv"
        os.makedirs(f"{folder}/log", exist_ok=True)
        return folder

    def starts_box(self):
        """The folders and the lock of a box that runs."""
        self.name = "boxnow"
        folder = f"{self.data}/box/copies/{self.name}"
        for name in ["before", "work"]:
            shutil.copytree(f"{self.home}/shop", f"{folder}/{name}", symlinks=True,
                            ignore=shutil.ignore_patterns("node_modules", "dist"))
        self.work = f"{folder}/work"
        is_now, seen = time.time(), os.stat(self.work)
        time_of = [int(is_now), 0]
        copy = {"project": f"{self.home}/shop", "before": f"{folder}/before", "work": self.work,
                "left_out": [], "files": 4, "hidden": [], "read_at": time_of, "made_at": time_of,
                "work_is": [seen.st_dev, seen.st_ino]}
        with open(f"{folder}/box.json", "w") as file:
            json.dump({"host": "claude", "started_at": self.at(1140), "copy": copy,
                       "keys": ["STRIPE_SECRET_KEY"]}, file)
        lock = open(f"{folder}/lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        time.sleep(1.1)
        write(self.work, {"src/cart.ts": 61, "src/store.ts": 22})
        steps = [("read", "src/cart.ts"), ("read", "src/api.ts"),
                 ("shell", 'grep -rn "localStorage" src'), ("write", "src/store.ts"),
                 ("shell", "npm test"), ("read", "test/cart.test.ts"), ("write", "src/cart.ts"),
                 ("shell", "npm test -- cart"), ("shell", "npm run dev"), ("write", "src/cart.ts"),
                 ("shell", "curl -s localhost:3000/cart"), ("shell", "npx tsc --noEmit"),
                 ("write", "src/cart.ts"), ("shell", "npm test -- cart")]
        for number, (kind, what) in enumerate(steps):
            self.boxed(kind, what, 960 - 72 * number)
        self.line("claude", "shop", 5, in_box=self.name, event="key-used",
                  key="STRIPE_SECRET_KEY", to="api.stripe.com", request="GET /v1/charges",
                  status=200)
        return lock

    def boxed(self, kind, what, ago=0):
        what = what if kind == "shell" else f"/work/{what}"
        self.did("claude", "shop", kind, what, ago, folder=self.inside(), in_box=self.name)

    def hears(self, project, session, **event):
        """The words that Claude gives rv."""
        call = {"session_id": session, "cwd": f"{self.home}/{project}", **event}
        self.run(project, f"{self.data}/bin/rv", "hear", "claude", text=json.dumps(call))

    def answers(self):
        """A third agent ends with an answer, and a question."""
        self.hears("blog", "ideas", hook_event_name="UserPromptSubmit", prompt=ASKED)
        for command in ["ls", "git status", "git log --oneline"]:
            self.asks("blog", command, "claude", session="ideas")
        self.hears("blog", "ideas", hook_event_name="Stop", last_assistant_message=ANSWER)

    def goes_on(self):
        """What happens while somebody watches: first the two, then the third."""
        self.now = datetime.datetime.now(datetime.timezone.utc)
        if self.went_on:
            return self.answers()
        self.went_on = True
        self.asks("api", "rm -rf dist/old")
        shutil.rmtree(f"{self.home}/api/dist/old", ignore_errors=True)
        write(self.work, {"src/api.ts": 21})
        self.boxed("write", "src/api.ts")
        self.asks("api", "git push --force origin main")
        self.asks("api", "git push --force-with-lease")
        self.boxed("shell", "npm run build")


def write(folder, files):
    for name, lines in files.items():
        os.makedirs(os.path.dirname(f"{folder}/{name}"), exist_ok=True)
        with open(f"{folder}/{name}", "w") as file:
            file.writelines(f"line {number}\n" for number in range(lines))


def play(home, columns, rows, picture, goes_on, out=1, given=0):
    """rv term in a terminal of its own, whose words go on to `out`."""
    child, terminal = pty.fork()
    if child == 0:
        os.chdir(home + "/shop")
        time.sleep(0.2)
        os.execve(f"{home}/.rv/bin/rv", ["rv", "term"], look.around(home))
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
    ahead, rest = ["~4", *STORY], 0
    while True:
        ready = select.select([terminal] + ([given] if given is not None else []), [], [], 0.05)[0]
        if given in ready:
            os.write(terminal, os.read(given, 1024))
        if terminal in ready:
            try:
                said = os.read(terminal, 65536)
            except OSError:
                break
            if not said:
                break
            out(said, terminal) if callable(out) else os.write(out, said)
        if time.time() < rest or not ahead:
            continue
        key, rest = ahead.pop(0), time.time() + 0.7
        if key.startswith("="):
            picture(key[1:])
        elif key.startswith("~"):
            rest = time.time() + float(key[1:])
        elif key == "+":
            goes_on()
            rest = time.time() + 3
        else:
            os.write(terminal, KEYS.get(key, key.encode()))
    os.waitpid(child, 0)
    if ahead:
        picture("ended-early")


def show(home, columns, rows, mark):
    """Runs in the window."""
    while not os.path.exists(mark + ".go"):
        time.sleep(0.05)
    tty.setraw(0)

    play(home, int(columns), int(rows), lambda name: ask_for(f"{mark}.shot={name}"),
         lambda: ask_for(f"{mark}.more"))
    open(mark + ".ready", "w").close()


def ask_for(file):
    open(file, "w").close()
    while os.path.exists(file):
        time.sleep(0.05)


def pictures(day, theme, columns, rows, folder, work):
    name = f"{theme}-{columns}x{rows}"
    mark, title = f"{work}/{name}", f"rv term {name}"
    with open(mark + ".command", "w") as file:
        file.write(f"#!/bin/bash\nprintf '\\033]0;{title}\\007'\nexec /usr/bin/python3 "
                   f"'{os.path.abspath(__file__)}' --show '{day.home}' {columns} {rows} '{mark}'\n")
    os.chmod(mark + ".command", 0o755)
    subprocess.run(["open", "-g", "-a", "Terminal", mark + ".command"], check=True)
    number, until = "", time.time() + 30
    while not number and time.time() < until:
        time.sleep(0.2)
        number = look.window(title)
    for what in [f'set current settings of selected tab of window id {number} to settings set '
                 f'"{PROFILES[theme]}"',
                 f"set number of columns of window id {number} to {columns}",
                 f"set number of rows of window id {number} to {rows}"]:
        said = look.terminal(what)
        if said.returncode:
            print(name, said.stderr.strip(), flush=True)
    time.sleep(1)
    open(mark + ".go", "w").close()
    until = time.time() + 120
    while not os.path.exists(mark + ".ready") and time.time() < until:
        for asked in glob.glob(f"{mark}.shot=*"):
            time.sleep(0.2)
            took = look.shoot(number, f"{folder}/{name}-{asked.split('=', 1)[1]}.png")
            print(name, asked.split("=", 1)[1], took.stderr or "ok", flush=True)
            os.remove(asked)
        if os.path.exists(mark + ".more"):
            day.goes_on()
            os.remove(mark + ".more")
        time.sleep(0.05)
    look.terminal(f"close window id {number} saving no")


def text(day, columns, rows):
    import re
    import pyte
    screen = pyte.Screen(columns, rows)
    stream = pyte.ByteStream(screen)

    def said(words, terminal):
        for asked, answer in [(b"\x1b]11;?", b"\x1b]11;rgb:1010/1010/1010\x07"),
                              (b"\x1b[c", b"\x1b[?62c")]:
            if asked in words:
                os.write(terminal, answer)
        stream.feed(re.sub(rb"\x1b\[\?2026[hl]", b"", words))

    def picture(name):
        print(f"=== {name}", *(line.rstrip() for line in screen.display), sep="\n", flush=True)

    play(day.home, columns, rows, picture, day.goes_on, said, None)


def main():
    in_text = sys.argv[1] == "--text"
    rv = os.path.abspath(sys.argv[2 if in_text else 1])
    work = os.path.realpath(tempfile.mkdtemp(prefix="rv-", dir="/tmp"))
    try:
        for theme in ["dark"] if in_text else PROFILES:
            for columns, rows in SIZES:
                day = Day(f"{work}/{theme}{columns}", rv)
                if in_text:
                    text(day, columns, rows)
                else:
                    folder = os.path.abspath(sys.argv[2])
                    os.makedirs(folder, exist_ok=True)
                    pictures(day, theme, columns, rows, folder, work)
    finally:
        look.clean_up(work)
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    if sys.argv[1] == "--show":
        show(*sys.argv[2:6])
    else:
        main()
