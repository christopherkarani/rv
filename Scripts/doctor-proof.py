#!/usr/bin/env python3
"""Real-binary proof of rv doctor's proof calls and of its keeper (DOCTOR-02, DOCTOR-05).

Usage: Scripts/doctor-proof.py prove|heal [BIN-DIR]   (default .build/debug)

A throwaway home with settings for Claude Code, Codex and Cursor, rv set up
in it and its own rvd (Scripts/proof_home.py). The agents themselves aren't
here: Scripts/real-agents-proof.py runs doctor beside the real ones.

prove  every wired agent's own hook is asked to stop `rm -rf ~` and does;
       nothing runs and the user's log stays clean; a hook that answers
       nothing, or that is gone, fails doctor until `rv setup` is run.
heal   `rv doctor --heal` puts back a hook that vanished and one that names
       another rv, and nothing else: it leaves settings, an agent turned
       off and a hook that fails its proof to the person, says each thing
       once, and writes an owner-only history without paths or commands.
One JSON line per check; exit 0 when every check passed. About 10 seconds.
"""
from __future__ import annotations

import fcntl
import json
import os
import shutil
import stat
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from proof_home import Checks, ProofHome, ROOT  # noqa: E402

AGENTS = ("claude", "codex", "cursor")
CLAUDE = ".claude/settings.json"
PLAIN = '{"model": "opus"}\n'
ADAPTER = ".claude/hooks/rv-guard.py"
SILENT = "import sys\nsys.exit(0)\n"
CONFIG = ".config/rv/config.json"
HISTORY = ".config/rv/doctor-history.jsonl"


class Doctor:
    def __init__(self, place: ProofHome) -> None:
        self.place = place
        self.look()

    def look(self) -> "Doctor":
        done = self.place.rv("doctor", "--json")
        self.code = done.returncode
        try:
            self.report = json.loads(done.stdout)
        except ValueError:
            raise SystemExit("rv doctor --json gave no JSON: " + (done.stdout + done.stderr)[-600:])
        return self

    def proved(self) -> list:
        return sorted(proof["host"] for proof in self.report.get("proofs") or [] if proof["proved"])

    def failing(self) -> dict:
        return {row["id"]: row["fix"] for row in self.report.get("problems") or [] if row["severity"] == "fail"}

    def is_well(self) -> bool:
        return self.code == 0 and self.report["ok"] and self.proved() == sorted(AGENTS) and not self.failing()

    def says(self) -> dict:
        return {"exit": self.code, "healthy": self.report["ok"], "proved": self.proved(), "failing": self.failing()}


def furnish(place: ProofHome) -> None:
    place.make_project({"README.md": "# proof\n"})
    place.write(CLAUDE, PLAIN)
    place.write(".codex/config.toml", 'model = "proof"\n')
    place.write(".cursor/hooks.json", '{"version": 1, "hooks": {}}\n')
    place.start_rvd()
    place.rv("setup", check=True)


def prove(check: Checks, place: ProofHome) -> None:
    canary = place.write("Documents/tax.txt", "tax\n")
    doctor = Doctor(place)
    check("after rv setup every agent's own hook stops `rm -rf ~`", doctor.is_well(), **doctor.says())
    check("nothing ran", place.read(canary) == "tax\n")
    log = place.rv("log").stdout
    check("the proof calls stay out of rv log", "No agent commands" in log and "rm -rf" not in log, log=log[-400:])

    def breaks(name: str, problem: str, change) -> None:
        change()
        doctor.look()
        check("%s: doctor fails and says rv setup" % name,
              doctor.code == 1 and not doctor.report["ok"] and doctor.failing() == {problem: "rv setup"}, **doctor.says())
        place.rv("setup", check=True)
        doctor.look()
        check("%s: rv setup puts it right" % name, doctor.is_well(), **doctor.says())

    breaks("a hook that answers nothing", "hook-not-proved", lambda: place.write(ADAPTER, SILENT))
    breaks("settings written over without the hook", "hook-lost", lambda: place.write(CLAUDE, PLAIN))
    breaks("an agent's whole folder gone", "hook-lost", lambda: shutil.rmtree(place.path(".claude")))
    check("nothing ran in any of them", place.read(canary) == "tax\n")


def heal(check: Checks, place: ProofHome) -> None:
    def keeper(**env) -> tuple:
        done = place.rv("doctor", "--heal", **env)
        return done.returncode, done.stdout.split("\n")[:-1]

    def history() -> list:
        return [json.loads(line) for line in place.read(place.path(HISTORY)).splitlines()]

    config = place.write(CONFIG, '{"guard": {"hosts": {"cursor": "observe"}}, "packs": {"enabled": ["database.postgresql"]}}\n')
    before, wired = place.read(config), place.read(place.path(CLAUDE))
    check("with nothing wrong the keeper does nothing", keeper() == (0, []) and history() == [], history=history())

    place.write(CLAUDE, PLAIN)
    said = keeper()
    check("a hook that vanished is put back", said == (0, ["broke hook-lost-claude", "healed hook-lost-claude"])
          and place.read(place.path(CLAUDE)) == wired, said=said)
    # The command names rv twice: for the adapter, and as what it asks first.
    place.write(CLAUDE, wired.replace(place.bin, "/opt/old-rv"))
    said = keeper()
    check("a hook that names another rv is put right", said == (0, ["broke hook-old-claude", "healed hook-old-claude"])
          and place.read(place.path(CLAUDE)) == wired, said=said)
    doctor = Doctor(place)
    check("doctor finds nothing wrong afterwards", doctor.is_well(), **doctor.says())

    place.write(CLAUDE, PLAIN)
    refused = keeper(CLAUDECODE="1")
    check("inside an agent it refuses and changes nothing",
          refused == (2, []) and place.read(place.path(CLAUDE)) == PLAIN, said=refused)
    with open(place.path(".config/rv/keeper.lock"), "w", encoding="utf-8") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        said = keeper()
        check("a second keeper leaves the work to the first",
              said == (0, []) and place.read(place.path(CLAUDE)) == PLAIN, said=said)
    keeper()

    place.write(ADAPTER, SILENT)
    first, again = keeper(), keeper()
    check("a hook that fails its proof waits for the person, who hears it once",
          first == (0, ["needs-you hook-proof-claude"]) and again == (0, [])
          and place.read(place.path(ADAPTER)) == SILENT, first=first, again=again)
    check("rules, watch mode and settings are as they were", place.read(config) == before, config=place.read(config))
    place.rv("setup", check=True)
    said = keeper()
    check("what the person fixed is noted", said == (0, ["fixed-by-you hook-proof-claude"]), said=said)
    lines = history()
    text = json.dumps(lines)
    mode = stat.S_IMODE(os.stat(place.path(HISTORY)).st_mode)
    check("the history is the owner's alone, with no path, key or command in it",
          mode == 0o600 and all(set(line) == {"at", "check", "kind", "words"} for line in lines)
          and "/" not in text and "rm -rf" not in text, mode=oct(mode), history=lines)
    told = place.rv("doctor", "history").stdout
    check("rv doctor history tells it", "Healed by rv" in told and "Fixed by you" in told, told=told[-600:])
    for left_out in ("a stopped rvd is started again", "launchd or systemd runs the keeper", "the notification on a Mac"):
        check.leaves_out(left_out)


def main() -> int:
    part = {"prove": prove, "heal": heal}.get(sys.argv[1] if len(sys.argv) > 1 else "")
    if part is None:
        sys.exit(__doc__)
    check = Checks()
    place = ProofHome(sys.argv[2] if len(sys.argv) > 2 else os.path.join(ROOT, ".build", "debug"))
    try:
        furnish(place)
        part(check, place)
    finally:
        place.close()
    return check.finish()


if __name__ == "__main__":
    sys.exit(main())
