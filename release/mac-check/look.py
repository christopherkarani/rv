#!/usr/bin/env python3
"""Takes a picture of every rv2 screen in the Mac's own Terminal.

    look.py RV FOLDER      RV is the program, FOLDER gets the pictures

Everything happens in a home folder that goes away. The windows open behind
the others, and each closes when its picture is taken.
"""
import fcntl, json, os, pty, select, shutil, struct, subprocess, sys, tempfile, termios, time, tty

ROWS, COLUMNS = 36, 80
KEYS = {"UP": b"\x1b[A", "DOWN": b"\x1b[B", "ENTER": b"\r", "ESC": b"\x1b", "SPACE": b" "}
AGENTS = [".claude", ".codex", ".cursor", ".grok", ".config/opencode", ".pi", ".hermes",
          ".openclaw", ".gemini/config"]
DAY = ["npm test", "rm -rf dist", "git reset --hard", "sed -i.bak s/one/two/ a.txt", "ls -la",
       "cat package.json", "git status", "rm -rf src/legacy", "git push --force origin main"]
# The home, a name, the keys, the command.
SCREENS = [
    ("many", "setup-many", "", "rv2 setup"), ("many", "home-many", "", "rv2"),
    ("many", "doctor-many", "", "rv2 doctor"),
    ("few", "setup", "", "rv2 setup"), ("few", "home", "", "rv2"), ("few", "why", "", "rv2 why"),
    ("few", "log", "", "rv2 log"), ("few", "undo", "", "rv2 undo"),
    ("few", "test-stop", "", "rv2 test 'git push --force'"),
    ("few", "test-run", "", "rv2 test 'npm test'"), ("few", "protect", "DOWN SPACE", "rv2 protect"),
    ("few", "doctor", "", "rv2 doctor"), ("few", "help", "", "rv2 --help"),
    ("few", "help-undo", "", "rv2 undo --help"), ("few", "typo", "", "rv2 protcet pulumi"),
    ("few", "error", "", "rv2 protect vercel"), ("few", "keys", "", "rv2 keys"),
    ("few", "mcp", "", "rv2 mcp"), ("few", "browser", "", "rv2 browser"),
    ("few", "undone", "ENTER", "rv2 undo"), ("few", "log-after", "", "rv2 log"),
    ("few", "uninstall-ask", "", "rv2 uninstall"), ("few", "uninstalled", "y", "rv2 uninstall"),
]
# Its pictures while it moves are numbered.
FILMED = "setup-many"


def around(home):
    return {"HOME": home, "PATH": home + "/.local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            "TERM": "xterm-256color", "COLORTERM": "truecolor", "LANG": "en_US.UTF-8",
            "DO_NOT_TRACK": "1", "GIT_CONFIG_NOSYSTEM": "1"}


def seed(home, rv, agents):
    """A home with rv, a project, and a day of an agent's work."""
    for folder in [".rv2/bin", ".local/bin", "shop/dist", "shop/src/legacy", *agents]:
        os.makedirs(f"{home}/{folder}")
    shutil.copy2(rv, f"{home}/.rv2/bin/rv")
    lib = os.path.join(os.path.dirname(rv), "../lib")
    if os.path.isdir(lib):
        shutil.copytree(lib, f"{home}/.rv2/lib", symlinks=True)
    os.symlink(f"{home}/.rv2/bin/rv", f"{home}/.local/bin/rv2")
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
    run(f"{home}/.rv2/bin/rv", "setup")
    for command in DAY:
        call = {"hook_event_name": "PreToolUse", "session_id": "s1", "cwd": shop,
                "tool_name": "Bash", "tool_input": {"command": command}}
        answer = run(f"{home}/.rv2/bin/rv", "hook", "claude", input=json.dumps(call))
        # A line about kept files is no stop.
        if '"deny"' not in answer.stdout:
            run("bash", "-c", command)


def show(home, keys, command, mark):
    """Runs in the window: the command in a terminal of its own, and keys."""
    size = struct.pack("HHHH", ROWS, COLUMNS, 0, 0)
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
    while time.time() - start < 40:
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
            quiet, has_begun = time.time(), True
        elif has_begun and time.time() - quiet > 1:
            if not waiting:
                if time.time() - quiet > 2.5:
                    break
                continue
            key = waiting.pop(0)
            os.write(terminal, KEYS.get(key, key.encode()))
            quiet = time.time()
    os.write(1, b"\x1b[?25l")
    open(mark + ".ready", "w").close()
    while not os.path.exists(mark + ".taken"):
        time.sleep(0.1)
    os.kill(child, 9)


def terminal(script):
    return subprocess.run(["osascript", "-e", f'tell application "Terminal" to {script}'],
                          capture_output=True, text=True)


def window(title):
    return terminal(f'get id of first window whose name contains "{title}"').stdout.strip()


def shoot(number, file):
    return subprocess.run(["screencapture", "-x", "-o", "-l", number, file],
                          capture_output=True, text=True)


def picture(home, name, keys, command, folder, work):
    mark = f"{work}/{name}"
    with open(mark + ".command", "w") as file:
        title = f"rv2 look {name}"
        file.write(f"#!/bin/bash\nprintf '\\033]0;{title}\\007\\033[8;{ROWS};{COLUMNS}t'\nsleep 0.5\n"
                   f"exec /usr/bin/python3 '{os.path.abspath(__file__)}' --show '{home}' '{keys}' "
                   f"\"{command}\" '{mark}'\n")
    os.chmod(mark + ".command", 0o755)
    subprocess.run(["open", "-g", "-a", "Terminal", mark + ".command"], check=True)
    number, shots = "", 0
    until = time.time() + 60
    while not os.path.exists(mark + ".ready") and time.time() < until:
        if name == FILMED and number:
            shots += 1
            shoot(number, f"{folder}/{name}-{shots:02}.png")
        elif name == FILMED:
            number = window(title)
        time.sleep(0.1)
    number = number or window(title)
    if os.path.exists(f"{folder}/{name}.png"):
        os.remove(f"{folder}/{name}.png")
    took = shoot(number, f"{folder}/{name}.png")
    is_there = os.path.exists(f"{folder}/{name}.png")
    print(name, "ok" if is_there else f"no picture: {took.stderr}", flush=True)
    open(mark + ".taken", "w").close()
    time.sleep(0.5)
    if number:
        terminal(f"close window id {number} saving no")


def main():
    rv, folder = os.path.abspath(sys.argv[1]), os.path.abspath(sys.argv[2])
    os.makedirs(folder, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="rv2-look-", dir="/private/tmp") as work:
        homes = {"many": f"{work}/many", "few": f"{work}/few"}
        seed(homes["many"], rv, AGENTS)
        seed(homes["few"], rv, AGENTS[:2])
        for home, name, keys, command in SCREENS:
            picture(homes[home], name, keys, command, folder, work)


if __name__ == "__main__":
    if sys.argv[1] == "--show":
        show(*sys.argv[2:6])
    else:
        main()
