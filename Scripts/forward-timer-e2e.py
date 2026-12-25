#!/usr/bin/env python3
"""Real-systemd proof of `rv audit forward --install` on Linux (AUDIT-02).

Usage: Scripts/forward-timer-e2e.py <folder of built rv binaries> [--second-run]

As root, on a throwaway Linux machine where systemd is running. Everything
rv does happens as an account this script makes and takes away again, with
rv in its ~/.local/bin and a receiver on 127.0.0.1:
- without a systemd user manager, `--install` writes nothing and gives the
  crontab line;
- with one, it writes a user timer and systemd starts it: the audit trail
  arrives by itself, at the address as typed, and the next run is at most
  five minutes away;
- a credential in the command is refused, never written into a unit;
- `rv connect status` says the forwarding is scheduled;
- `rv uninstall` stops the timer and leaves none of rv's units.
`--second-run` also waits the five minutes for the timer's next run.
Exit 0 when every step passes.
"""
import atexit, glob, http.server, json, os, pathlib, pty, pwd, re, secrets, select, shutil, signal, subprocess, sys, tempfile, threading, time

ACCOUNT = "rv-e2e-timer"
TIMER, SERVICE = "dev.rv.audit-forward.timer", "dev.rv.audit-forward.service"
INTERVAL = 300
STEPS = []
RECEIVED = []


def step(name, ok, detail=""):
    STEPS.append(bool(ok))
    print(("PASS " if ok else "FAIL ") + name + ("" if ok or not detail else f"\n     {str(detail)[-2000:]}"), flush=True)
    return ok


def wait(seconds, ready):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if ready():
            return True
        time.sleep(0.5)
    return bool(ready())


class Receiver(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        RECEIVED.append((self.path, self.rfile.read(int(self.headers["Content-Length"])).decode()))
        self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *_):
        pass


def take_away():
    subprocess.run(["loginctl", "disable-linger", ACCOUNT], capture_output=True)
    subprocess.run(["loginctl", "terminate-user", ACCOUNT], capture_output=True)
    subprocess.run(["pkill", "-KILL", "-u", ACCOUNT], capture_output=True)
    wait(10, lambda: subprocess.run(["pgrep", "-u", ACCOUNT], capture_output=True).returncode != 0)
    subprocess.run(["userdel", "--remove", ACCOUNT], capture_output=True)


def stage(build, home, owner):
    """rv where the installer puts it, with the Swift runtime beside it."""
    folder = home / ".local/bin"
    folder.mkdir(parents=True)
    files = [build / name for name in ("rv", "rvd", "rv-isolation-exec")] + sorted(build.glob("rv_*.bundle"))
    files += sorted(build.glob("rv_*.resources"))
    for line in subprocess.run(["ldd", build / "rv"], capture_output=True, text=True, check=True).stdout.splitlines():
        library = re.search(r"=> (/\S+)", line)
        if library and not library[1].startswith(("/lib/", "/lib64/", "/usr/lib/x86_64", "/usr/lib/aarch64", "/usr/lib64/")):
            files.append(pathlib.Path(library[1]))
    for file in files:
        target = folder / file.name
        shutil.copytree(file, target) if file.is_dir() else shutil.copy(file, target)
    subprocess.run(["chown", "-R", f"{owner.pw_uid}:{owner.pw_gid}", home], check=True)
    return folder / "rv"


def main():
    arguments = [word for word in sys.argv[1:] if word != "--second-run"]
    if len(arguments) != 1:
        sys.exit(__doc__)
    if os.geteuid() != 0 or not os.path.isdir("/run/systemd/system"):
        sys.exit("forward-timer-e2e: run as root on a throwaway machine where systemd is running")
    try:
        pwd.getpwnam(ACCOUNT)
        sys.exit(f"forward-timer-e2e: the account {ACCOUNT} exists already; not touching it")
    except KeyError:
        pass
    password = "e2e-Fake-" + secrets.token_hex(8)
    subprocess.run(["useradd", "--create-home", "--shell", "/bin/bash", ACCOUNT], check=True)
    atexit.register(take_away)
    subprocess.run(["chpasswd"], input=f"{ACCOUNT}:{password}\n", text=True, check=True)
    owner = pwd.getpwnam(ACCOUNT)
    home = pathlib.Path(owner.pw_dir)
    rv = stage(pathlib.Path(arguments[0]).resolve(), home, owner)
    units = home / ".config/systemd/user"
    session = {}

    def command(*words):
        env = {"HOME": str(home), "USER": ACCOUNT, "LOGNAME": ACCOUNT, "SHELL": "/bin/bash", "LANG": "C.UTF-8",
               "PATH": f"{home}/.local/bin:/usr/bin:/bin", **session}
        return ["setpriv", f"--reuid={owner.pw_uid}", f"--regid={owner.pw_gid}", "--init-groups", "env", "-i",
                *(f"{key}={value}" for key, value in env.items()), *map(str, words)]

    def run(*words):
        done = subprocess.run(command(*words), cwd=home, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=120)
        return done.returncode, done.stdout + done.stderr

    def on_a_terminal(*words):
        """Runs `words` on a terminal and types the password when asked."""
        child, terminal = pty.fork()
        if child == 0:
            os.chdir(home)
            os.execvp("setpriv", command(*words))
        said, asked, end = b"", 0, time.monotonic() + 120
        while time.monotonic() < end:
            if select.select([terminal], [], [], 1)[0]:
                try:
                    piece = os.read(terminal, 65536)
                except OSError:
                    break
                if not piece:
                    break
                said += piece
                if said.count(b"assword") > asked:
                    asked += 1
                    os.write(terminal, password.encode() + b"\n")
        else:
            os.kill(child, signal.SIGKILL)
        return os.waitstatus_to_exitcode(os.waitpid(child, 0)[1]), said.decode(errors="replace")

    def event(session_name):
        line = {"timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "rule_id": "core.git:reset-hard",
                "host": "claude", "tool": "Bash", "session": session_name}
        config = home / ".config/rv"
        run("mkdir", "-p", "-m", "700", config)
        run("sh", "-c", 'printf "%s\\n" "$1" >> "$2"', "sh", json.dumps(line), config / "blocks.jsonl")

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Receiver)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    path = "/in%20box"
    address = f"http://127.0.0.1:{server.server_port}{path}"
    install = [rv, "audit", "forward", "--to", address, "--format", "rv", "--install"]
    event("before-the-timer")

    code, said = run(*install)
    line = "*/5 * * * * " + " ".join(f"'{word}'" for word in [rv, *install[1:-1]]).replace("%", "\\%")
    step("without a user manager, --install gives the crontab line and writes nothing",
         code != 0 and line in said and not units.exists(), said)

    subprocess.run(["loginctl", "enable-linger", ACCOUNT], check=True)
    session["XDG_RUNTIME_DIR"] = f"/run/user/{owner.pw_uid}"
    if not step("the account has a systemd user manager", wait(30, lambda: run("systemctl", "--user", "show-environment")[0] == 0),
                run("systemctl", "--user", "show-environment")[1]):
        return

    code, said = run(*install, "--header", "Authorization=Bearer not-a-real-token")
    step("a credential in the command is refused, and no unit is written",
         code != 0 and "${secret:NAME}" in said and "not-a-real-token" not in said and not units.exists(), said)

    code, said = run(*install)
    step("--install writes the timer and says how to look at it and take it away",
         code == 0 and (units / TIMER).exists() and (units / SERVICE).exists() and "systemctl --user disable --now" in said
         and "logs out" not in said, said)

    def journal():
        return run("systemctl", "--user", "status", "--no-pager", TIMER, SERVICE)[1]

    step("the audit trail arrives by itself, at the address as typed",
         wait(60, lambda: RECEIVED) and RECEIVED[0][0] == path and "before-the-timer" in RECEIVED[0][1],
         f"{RECEIVED}\n{journal()}")

    def next_run():
        rows = json.loads(run("systemctl", "--user", "list-timers", "--all", "--output=json")[1] or "[]")
        return next((row["next"] / 1e6 - time.time() for row in rows if row["unit"] == TIMER and row["next"]), None)

    wait(10, next_run)
    left = next_run()
    step("the next run is at most five minutes away", left is not None and 0 < left <= INTERVAL + 20, f"{left} s\n{journal()}")

    code, said = run(rv, "connect", "status", "--json")
    step("rv connect status says it is scheduled", code == 0 and json.loads(said)["scheduled"] is True, said)

    if "--second-run" in sys.argv:
        event("after-the-first-run")
        step("the timer runs again by itself, and sends only what is new",
             wait(INTERVAL + 60, lambda: len(RECEIVED) > 1) and "after-the-first-run" in RECEIVED[1][1]
             and "before-the-timer" not in RECEIVED[1][1], f"{RECEIVED}\n{journal()}")

    code, said = on_a_terminal(rv, "uninstall", "--json")
    left = sorted(name for name in glob.glob(f"{units}/**", recursive=True) if "dev.rv" in name)
    known = run("systemctl", "--user", "list-timers", "--all", "--no-pager")[1]
    step("rv uninstall stops the timer and leaves none of rv's units",
         code == 0 and not left and TIMER not in known, f"{said}\n{left}\n{known}")


main()
sys.exit(0 if STEPS and all(STEPS) else 1)
