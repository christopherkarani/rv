#!/usr/bin/env python3
"""Real-binary proof that rv's commands do not loosen its rules with nobody to ask (GATE-01).

Usage: Scripts/gate-change-proof.py <path-to-rv>

Throwaway HOME, never the real ~/.config/rv, and no terminal, which is what
an agent has:
- a change that tightens goes through and is logged as tightening;
- one that loosens is refused (exit 77): the config and the log stay as they were;
- a lost policy history stops a rule from being saved and names
  `rv policy reset-log`, which previews freely and saves only for the owner;
- a key's new value is logged by name with who approved it, and a swap the
  log cannot hold leaves the old value.
Each command asks before it writes, so this says nothing about the check at
the write itself; the tests the ledger row names do.
The key steps need the Secret Service (secret-tool, dbus-run-session and
gnome-keyring-daemon) and run in a private D-Bus session with a throwaway
keyring. rv prefers the login session's bus, so on a machine that has one
they are not tested rather than write to your keyring.
Exit 0 when every step passes.
"""
import json, os, shutil, stat, subprocess, sys, tempfile

if len(sys.argv) != 2:
    sys.exit(__doc__)
RV = os.path.abspath(sys.argv[1])
IN_KEYRING = os.environ.get("RV_PROOF_KEYRING") == "1"
STEPS = []


def step(name, ok, detail=""):
    STEPS.append(ok)
    print(("PASS " if ok else "FAIL ") + name + (f" ({detail})" if detail and not ok else ""), flush=True)


root = tempfile.mkdtemp(prefix="rv-gate-change-")
home = os.path.join(root, "home")
config = os.path.join(home, ".config", "rv")
log = os.path.join(config, "audit.jsonl")
os.makedirs(config, mode=0o700)
env = {"HOME": home, "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "USER": os.environ.get("USER", "rvproof")}
if IN_KEYRING:
    env["DBUS_SESSION_BUS_ADDRESS"] = os.environ["DBUS_SESSION_BUS_ADDRESS"]


def rv(*args, given=""):
    done = subprocess.run([RV, *args], env=env, input=given, capture_output=True, text=True, timeout=60)
    return done.returncode, (done.stdout + done.stderr).strip()[-300:]


def files():
    found = {}
    for name in sorted(os.listdir(config)):
        path = os.path.join(config, name)
        if os.path.isfile(path) and name.endswith((".json", ".jsonl", ".toml", ".yaml")):
            with open(path, encoding="utf-8") as handle:
                found[name] = handle.read()
    return found


def newest():
    with open(log, encoding="utf-8") as handle:
        return json.loads(handle.readlines()[-1])


def rules():
    code, said = rv("packs", "enable", "database.postgresql")
    detail = newest()["detail"]
    step("a change that tightens needs nobody and is logged as tightening",
         code == 0 and detail["setting"] == "packs" and detail["direction"] == "tightening", f"exit {code}: {said} {detail}")
    before = files()
    for command in (["packs", "disable", "database.postgresql"], ["protect", "postgres", "off"],
                    ["allowlist", "add", "core.git:clean-force", "--reason", "proof"],
                    ["host", "mode", "claude", "observe"], ["observe", "on"]):
        code, said = rv(*command)
        step(f"rv {' '.join(command)} with nobody to ask is refused, and nothing is written",
             code == 77 and files() == before, f"exit {code}: {said}; changed: "
             + ", ".join(name for name, text in files().items() if before.get(name) != text))


def history():
    def deny(sentence):
        return rv("rule", sentence)

    code, said = deny("never force-push to main")
    lost = os.path.join(config, "policy-revisions.jsonl")
    step("an agent's stricter rule is saved, with a history", code == 0 and os.path.isfile(lost), f"exit {code}: {said}")
    os.remove(lost)
    before = files()
    code, said = deny("never git reset --hard")
    step("a rule rv cannot save because the history is gone names the way out",
         code == 1 and "rv policy reset-log" in said and files() == before, f"exit {code}: {said}")
    code, said = rv("policy", "reset-log")
    step("rv policy reset-log shows the rules it would start over from, and writes nothing",
         code == 0 and "policy history: missing" in said and "gitPush" in said and files() == before, f"exit {code}: {said}")
    code, said = rv("policy", "reset-log", "--save")
    step("rv policy reset-log --save with nobody to ask is refused, and nothing is written",
         code == 77 and files() == before, f"exit {code}: {said}")


def keys():
    first, second, third = "proof-first-value-1", "proof-second-value-2", "proof-third-value-3"

    def held():
        return subprocess.run(["secret-tool", "lookup", "service", "rv.secrets", "account", "PROOF_KEY"],
                              env=env, capture_output=True, text=True, timeout=30).stdout

    code, said = rv("secrets", "set", "PROOF_KEY", "--environment", given=first)
    step("a new key is stored and logged as added",
         code == 0 and held() == first and newest()["detail"].get("added") == "PROOF_KEY", f"exit {code}: {said}")
    code, said = rv("secrets", "set", "PROOF_KEY", given=second)
    detail = newest()["detail"]
    step("a new value for a held key is logged by name, with who approved it",
         code == 0 and held() == second and detail["setting"] == "secrets.value" and detail["changed"] == "PROOF_KEY"
         and detail["new"] == "replaced" and detail["authorized_by"] not in ("", "none"), f"exit {code}: {said} {detail}")
    # A log rv cannot append to: a directory where the file belongs.
    os.rename(log, log + ".kept")
    os.mkdir(log)
    code, said = rv("secrets", "set", "PROOF_KEY", given=third)
    os.rmdir(log)
    os.rename(log + ".kept", log)
    step("a swap the log cannot hold is refused and keeps the old value", code == 74 and held() == second, f"exit {code}: {said}")
    code, said = rv("secrets", "remove", "PROOF_KEY")
    detail = newest()["detail"]
    step("a removed key is logged as tightening",
         code == 0 and held() == "" and detail.get("removed") == "PROOF_KEY" and detail["direction"] == "tightening",
         f"exit {code}: {said} {detail}")
    text = "".join(files().values())
    step("no value is in the log or in secrets.json", not any(value in text for value in (first, second, third)))


def keyring_gap():
    missing = [tool for tool in ("secret-tool", "dbus-run-session", "gnome-keyring-daemon") if shutil.which(tool) is None]
    if missing:
        return "needs " + ", ".join(missing)
    try:
        if stat.S_ISSOCK(os.lstat(f"/run/user/{os.getuid()}/bus").st_mode):
            return "this account has a login session bus, and rv would use its keyring"
    except OSError:
        pass
    return None


try:
    if IN_KEYRING:
        keys()
    else:
        rules()
        history()
    code, said = rv("audit", "verify")
    step("the audit chain verifies" + (" after the key changes" if IN_KEYRING else ""), code == 0, said)
    if not IN_KEYRING:
        gap = keyring_gap()
        if gap:
            print(f"SKIP key values in the Secret Service: {gap}", flush=True)
        else:
            unlock = "printf proof | gnome-keyring-daemon --unlock --components=secrets >/dev/null 2>&1; "
            # Asked before the daemon holds its name, D-Bus would start a second, locked one.
            settle = ("tries=0; until dbus-send --session --print-reply --dest=org.freedesktop.DBus /org/freedesktop/DBus "
                      "org.freedesktop.DBus.NameHasOwner string:org.freedesktop.secrets | grep -q true || [ $tries -ge 50 ]; "
                      "do tries=$((tries + 1)); sleep 0.1; done; ")
            child = subprocess.run(
                ["dbus-run-session", "--", "sh", "-c", unlock + settle + 'exec "$@"', "sh", sys.executable, os.path.abspath(__file__), RV],
                env={**env, "RV_PROOF_KEYRING": "1"}, stderr=subprocess.DEVNULL, timeout=120)
            STEPS.append(child.returncode == 0)
finally:
    shutil.rmtree(root, ignore_errors=True)
print(f"{sum(STEPS)}/{len(STEPS)} steps passed" + (" (keys)" if IN_KEYRING else ""))
sys.exit(0 if STEPS and all(STEPS) else 1)
