#!/usr/bin/env python3
"""Takes a picture of every rv screen in the Mac's own Terminal.

    look.py RV FOLDER            RV is the program, FOLDER gets the pictures
    look.py --boxes RV FOLDER    how boxes start and end; gets about 2 GB

Everything happens in a home folder that goes away. The windows open behind
the others, and each closes when its picture is taken.
"""
import fcntl, json, os, pty, re, select, shutil, struct, subprocess, sys, tempfile, termios, time, tty

ROWS, COLUMNS = 36, 80
# Besides letters: `?words` waits until they show, `~2` waits seconds, `=name`
# takes a picture, `$` waits for the end, and HANGUP closes the terminal.
KEYS = {"CTRL-C": b"\x03", "UP": b"\x1b[A", "DOWN": b"\x1b[B", "ENTER": b"\r", "ESC": b"\x1b", "SPACE": b" "}
AGENTS = [".claude", ".codex", ".cursor", ".grok", ".config/opencode", ".pi", ".hermes",
          ".openclaw", ".gemini/config"]
DAY = ["npm test", "rm -rf dist", "git reset --hard", "sed -i.bak s/one/two/ a.txt", "ls -la",
       "cat package.json", "git status", "rm -rf src/legacy", "git push --force origin main"]
# Setup asks about the box: no, or every picture gets 1.2 GB.
SETUP = "?Download|Get.what ~1 n $"
# The home, a name, the keys, the command, and how wide the window is.
SCREENS = [
    ("many", "setup-many", SETUP, "rv setup"), ("many", "home-many", "", "rv"),
    ("many", "doctor-many", "", "rv doctor"),
    ("few", "setup", SETUP, "rv setup"), ("few", "setup-narrow", SETUP, "rv setup", 50), ("few", "home", "", "rv"), ("few", "why", "", "rv why"),
    ("few", "log", "", "rv log"), ("few", "undo", "", "rv undo"),
    ("few", "test-stop", "", "rv test 'git push --force'"),
    ("few", "test-off", "", "rv test 'terraform destroy'"),
    ("few", "test-run", "", "rv test 'npm test'"), ("few", "protect", "DOWN SPACE", "rv protect"),
    ("few", "doctor", "", "rv doctor"), ("few", "help", "", "rv --help"),
    ("few", "help-undo", "", "rv undo --help"), ("few", "typo", "", "rv protcet pulumi"),
    ("few", "error", "", "rv protect vercel"), ("few", "keys", "", "rv keys"),
    ("few", "mcp", "", "rv mcp"), ("few", "browser", "", "rv browser"),
    ("few", "keys-list", "", "rv keys list"), ("few", "held", "", "rv held"),
    ("few", "undo-late", "DOWN", "rv undo"), ("few", "log-stop", "ENTER", "rv log"),
    ("few", "guess", "", "rv docter"), ("few", "keys-add", "", "rv keys add stripe"),
    ("few", "home-narrow", "", "rv", 50), ("few", "undo-narrow", "DOWN", "rv undo", 50),
    ("few", "why-narrow", "", "rv why", 50), ("few", "help-narrow", "", "rv --help", 50),
    ("few", "undone", "ENTER", "rv undo"), ("few", "log-after", "", "rv log"),
    ("few", "uninstall-ask", "", "rv uninstall"), ("few", "uninstalled", "y", "rv uninstall"),
]
CLAUDE = "?Choose.the.text.style|trust.the.files|Let's.get.started|Not.logged.in"
QUIT = "CTRL-C ~0.5 CTRL-C $"
# Claude takes two Ctrl-C only when they come within a second.
LEAVE = "/exit ENTER $"
BOXES = [
    ("box", "box-first", f"?Getting.the.box ~8 =box-download {CLAUDE} ~2 =box-claude {LEAVE}", "rv claude"),
    ("box", "box-second", f"{CLAUDE} ~2 =box-second-claude {LEAVE}", "rv claude"),
    ("box", "STAND-IN", "", ""),
    ("box", "box-end", "?STAND-IN-WAITS ~1 =box-agent ENTER ?Let.it.in ~1 =box-question n $",
     "rv claude"),
    ("box", "held-list", "", "rv held"), ("box", "held-read", "ENTER", "rv held"),
    ("box", "held-in", "l ~1 =held-ask y", "rv held"), ("box", "box-undo", "", "rv undo"),
    ("box", "box-undone", "ENTER", "rv undo"), ("box", "box-log", "", "rv log"),
    ("box", "box-closed", "?STAND-IN-WAITS ~1 HANGUP ~20", "rv claude"),
    ("box", "home-away", "", "rv"), ("box", "home-after-away", "", "rv"),
    ("box", "box-end-narrow", "?STAND-IN-WAITS ~1 ENTER ?Let.it.in ~1 n $", "rv claude", 50),
    ("box", "opencode-left", f"?Sign.in.to ~3 =opencode-sign-in CTRL-C ~15 =opencode {QUIT}",
     "rv opencode"),
    ("box", "doctor-after", "", "rv doctor"),
]
# Their pictures while they move are numbered.
FILMED = ["setup-many", "box-second"]
MOST_FILMED = 60
# These may take long: the first one gets the engine, the image and Claude.
LONG = [name for _, name, keys, *_ in BOXES if "?" in keys]
WAITS = {"box-first": 1800, "opencode-left": 900}


def longest(name):
    """How many seconds a screen may take."""
    return WAITS.get(name, 180 if name in LONG else 40)


def around(home):
    return {"HOME": home, "PATH": home + "/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color", "COLORTERM": "truecolor", "LANG": "en_US.UTF-8",
            "DO_NOT_TRACK": "1", **({"RV_TEST_MSB": "1"} if "RV_TEST_MSB" in os.environ else {}),
            "GIT_CONFIG_NOSYSTEM": "1"}


def seed(home, rv, agents):
    """A home with rv, a project, and a day of an agent's work."""
    for folder in [".rv/bin", ".local/bin", "shop/dist", "shop/src/legacy", *agents]:
        os.makedirs(f"{home}/{folder}")
    shutil.copy2(rv, f"{home}/.rv/bin/rv")
    lib = os.path.join(os.path.dirname(rv), "../lib")
    if os.path.isdir(lib):
        shutil.copytree(lib, f"{home}/.rv/lib", symlinks=True)
    os.symlink(f"{home}/.rv/bin/rv", f"{home}/.local/bin/rv")
    files = {f"src/legacy/f{n}.ts": f"export const a{n} = 1\n" for n in range(1, 13)}
    files.update({"package.json": '{"name":"shop"}\n', "a.txt": "one\n", ".gitignore": "dist\n",
                  "dist/1.js": "js\n", "dist/2.js": "js\n"})
    shop = f"{home}/shop"
    for name, text in files.items():
        with open(f"{shop}/{name}", "w") as file:
            file.write(text)
    env = around(home)
    run = lambda *words, **more: subprocess.run(words, cwd=shop, env=env, text=True,
                                                capture_output=True, **more)
    for words in ["init -q -b main", "config user.name t", "config user.email t@example.com",
                  "add -A", "commit -qm one"]:
        run("git", *words.split())
    with open(f"{shop}/a.txt", "a") as file:
        file.write("work\n")
    run(f"{home}/.rv/bin/rv", "setup")
    for command in DAY:
        call = {"hook_event_name": "PreToolUse", "session_id": "s1", "cwd": shop,
                "tool_name": "Bash", "tool_input": {"command": command}}
        answer = run(f"{home}/.rv/bin/rv", "hook", "claude", input=json.dumps(call))
        # A line about kept files is no stop.
        if '"deny"' not in answer.stdout:
            run("bash", "-c", command)


def stand_in(home):
    """An agent that needs no sign-in, in Claude's place."""
    place = f"{home}/.rv/box/home/claude/.local/bin/claude"
    os.makedirs(os.path.dirname(place), exist_ok=True)
    if os.path.lexists(place):
        os.remove(place)
    shutil.copy2(os.path.join(os.path.dirname(os.path.abspath(__file__)), "stand-in.sh"), place)
    os.chmod(place, 0o755)


def words(raw):
    """What a terminal was sent, without colours and moves."""
    text = re.sub(r"\x1b\[\d*C", " ", raw.decode("utf-8", "replace"))
    return re.sub(r"\x1b\][^\x07\x1b]*(\x07|\x1b\\)|\x1b\[[0-9;:?<>=]*[ -/]*[@-~]", "", text)


def ask_for_picture(mark, name):
    open(f"{mark}.shot={name}", "w").close()
    while os.path.exists(f"{mark}.shot={name}"):
        time.sleep(0.05)


def show(home, keys, command, mark, columns):
    """Runs in the window: the command in a terminal of its own, and keys."""
    size = struct.pack("HHHH", ROWS, int(columns), 0, 0)
    os.write(1, b"\x1b[2J\x1b[3J\x1b[H\x1b[90m~/shop $\x1b[0m " + command.encode() + b"\r\n\r\n")
    # The window's own answers, such as its background, go on to the command.
    tty.setraw(0)
    child, terminal = pty.fork()
    if child == 0:
        os.chdir(home + "/shop")
        time.sleep(0.1)
        os.execve("/bin/bash", ["bash", "-c", command], around(home))
    fcntl.ioctl(terminal, termios.TIOCSWINSZ, size)
    waiting, quiet, start, has_begun = keys.split(), time.time(), time.time(), False
    seen, rest, most = b"", 0, longest(mark.rsplit("/", 1)[-1])
    while time.time() - start < most:
        ready = select.select([terminal, 0], [], [], 0.1)[0]
        if 0 in ready:
            os.write(terminal, os.read(0, 1024))
        if terminal in ready:
            try:
                said = os.read(terminal, 65536)
            except OSError:
                break
            if not said:
                break
            os.write(1, said)
            seen += said
            quiet, has_begun = time.time(), True
        if time.time() < rest:
            continue
        key = waiting[0] if waiting else ""
        if key == "$":
            continue
        if key.startswith("?"):
            if not re.search(key[1:], words(seen)):
                continue
            seen = b""
        elif key.startswith("~"):
            rest = time.time() + float(key[1:])
        elif key.startswith("="):
            ask_for_picture(mark, key[1:])
        elif key == "HANGUP":
            os.close(terminal)
            time.sleep(float(waiting[1][1:]))
            break
        elif has_begun and time.time() - quiet > 1:
            if not key:
                if time.time() - quiet > 2.5:
                    break
                continue
            os.write(terminal, KEYS.get(key, key.encode()))
            quiet = time.time()
        else:
            continue
        waiting.pop(0)
    os.write(1, b"\x1b[?25l")
    # Terminal draws a moment after it has the words.
    time.sleep(0.8)
    open(mark + ".ready", "w").close()
    while not os.path.exists(mark + ".taken"):
        time.sleep(0.1)
    try:
        os.kill(child, 9)
    except ProcessLookupError:
        pass


def terminal(script):
    return subprocess.run(["osascript", "-e", f'tell application "Terminal" to {script}'],
                          capture_output=True, text=True)


def window(title):
    return terminal(f'get id of first window whose name contains "{title}"').stdout.strip()


def shoot(number, file):
    return subprocess.run(["screencapture", "-x", "-o", "-l", number, file],
                          capture_output=True, text=True)


def picture(home, name, keys, command, folder, work, columns=COLUMNS):
    mark = f"{work}/{name}"
    with open(mark + ".command", "w") as file:
        title = f"rv look {name}"
        file.write(f"#!/bin/bash\nprintf '\\033]0;{title}\\007\\033[8;{ROWS};{columns}t'\nsleep 0.5\n"
                   f"exec /usr/bin/python3 '{os.path.abspath(__file__)}' --show '{home}' \"{keys.replace('$', chr(92) + '$')}\" "
                   f"\"{command}\" '{mark}' {columns}\n")
    os.chmod(mark + ".command", 0o755)
    subprocess.run(["open", "-g", "-a", "Terminal", mark + ".command"], check=True)
    number, shots, most = "", 0, longest(name) + 20
    until = time.time() + most
    while not os.path.exists(mark + ".ready") and time.time() < until:
        number = number or window(title)
        for asked in [one for one in os.listdir(work) if one.startswith(f"{name}.shot=")]:
            between = asked.split("=", 1)[1]
            shoot(number, f"{folder}/{between}.png")
            print(between, "ok", flush=True)
            os.remove(f"{work}/{asked}")
        if name in FILMED and number and shots < MOST_FILMED:
            shots += 1
            shoot(number, f"{folder}/{name}-{shots:02}.png")
        time.sleep(0.1)
    number = number or window(title)
    # The picture of an earlier run stays until there is a new one.
    took = shoot(number, f"{mark}.png")
    is_there = os.path.exists(f"{mark}.png")
    if is_there:
        shutil.move(f"{mark}.png", f"{folder}/{name}.png")
    print(name, "ok" if is_there else f"no picture: {took.stderr}", flush=True)
    if not is_there:
        sys.exit("The window is gone, or the display is off or locked. Start again.")
    open(mark + ".taken", "w").close()
    time.sleep(0.5)
    if number:
        terminal(f"close window id {number} saving no")


def clean_up(home):
    """Ends what still runs from this home. Its folder is in the command line."""
    listing = subprocess.run(["ps", "-axww", "-o", "pid=,command="], capture_output=True, text=True)
    for line in listing.stdout.splitlines():
        number, command = line.split(None, 1)
        if home in command and int(number) != os.getpid():
            try:
                os.kill(int(number), 9)
            except ProcessLookupError:
                pass


def main():
    boxes = sys.argv[1] == "--boxes"
    rv, folder = (os.path.abspath(one) for one in sys.argv[-2:])
    os.makedirs(folder, exist_ok=True)
    if shutil.which("caffeinate"):
        subprocess.Popen(["caffeinate", "-d", "-w", str(os.getpid())])
    # Short, because sockets have to fit below it.
    work = os.path.realpath(tempfile.mkdtemp(prefix="rv-", dir="/tmp"))
    try:
        homes = {name: f"{work}/{name}" for name in (["box"] if boxes else ["many", "few"])}
        for name, home in homes.items():
            seed(home, rv, AGENTS if name == "many" else AGENTS[:2])
        if boxes:
            os.makedirs(f"{homes['box']}/.config/opencode")
            with open(f"{homes['box']}/.config/opencode/opencode.json", "w") as file:
                file.write('{"model": "claude-agent/opus"}')
        else:
            # Somebody goes on in a file that the agent changed.
            time.sleep(6)
            with open(f"{homes['few']}/shop/a.txt", "a") as file:
                file.write("mine\n")
        for home, name, keys, command, *columns in BOXES if boxes else SCREENS:
            if name == "STAND-IN":
                stand_in(homes[home])
            else:
                picture(homes[home], name, keys, command, folder, work, *columns)
    finally:
        clean_up(work)
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    if sys.argv[1] == "--show":
        show(*sys.argv[2:7])
    else:
        main()
