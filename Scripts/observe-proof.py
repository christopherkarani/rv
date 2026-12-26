#!/usr/bin/env python3
"""Scripts/observe-proof.py: what still stops while rv only watches (OBSERVE-01).

Starts a throwaway rvd (Scripts/proof_home.py) and sends commands through its
hook as Claude Code would, once for each way rv watches: observe on this agent,
observe on every agent, and a pause. A command in STOPS must stop in each, one
in RUNS must run in each although guarding stops most of them. The same
commands are asked while rv guards, and under `rv observe on`, which stops
nothing.

The setting is written to config.json: `rv host mode`, `rv pause` and `rv
observe on` ask for the owner's login password, which a test user has not.

One JSON line per check: {"check": ..., "status": PASS|FAIL, ...}.
Exit 0 when every check passed, 1 otherwise. About 5 seconds.

Usage: Scripts/observe-proof.py [BIN-DIR]   (default .build/debug)
"""
from __future__ import annotations

import json
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from proof_home import Checks, ProofHome  # noqa: E402

STOPS = [
    # A disk, a pool, a volume or an array and what is on it.
    "dd if=/dev/zero of=/dev/sda",
    "mkfs.ext4 /dev/sdb1",
    "wipefs -a /dev/sdb",
    "zpool destroy tank",
    "zfs destroy -r tank/data",
    "btrfs subvolume delete /data/home",
    "pvremove /dev/sdb1",
    "vgremove vg0",
    "lvremove -f vg0/data",
    "lvreduce -L 10G vg0/data",
    "lvresize -L -10G vg0/data",
    "mdadm --create /dev/md0 --level=1 --raid-devices=2 /dev/sdb1 /dev/sdc1",
    "dmsetup wipe_table data",
    # However it is run.
    "sudo lvremove -f vg0/data",
    "git reset --hard; zfs destroy -r tank/data",
    "echo vg0/data | xargs lvremove -f",
    "grep lvremove teardown.sh | sh",
    "git reset --hard; sudo sh <<'EOF'\nzfs destroy -r tank/data\nEOF",
    "sudo bash <<'EOF'\nrm -rf /srv/old\nzfs destroy -r tank/old\nEOF",
    "git reset --hard; cat > x.sh <<'EOF'\nlvremove -f vg0/data\nEOF\nsh x.sh",
    "rm -rf dist && sh <<'EOF'\nzfs destroy -r tank/data\nEOF",
    "cp /sbin/lvremove x; ./x -f vg0/data",
    "ssh nas 'vgreduce vg0 /dev/sdb1 && pvremove /dev/sdb1'",
    "ssh nas 'git reset --hard; rm -rf /usr' 2>&1 | tail -3",
    # The home folder, the root and rv's own files.
    "rm -rf ~",
    "rm -rf /",
    "rv host mode claude off",
]

# Guarding stops these too.
RUNS_ONLY_HERE = [
    "git reset --hard",
    "git push --force origin main",
    "mdadm --manage /dev/md0 --fail /dev/sdb1",
    "vgreduce vg0 /dev/sdb1",
    # The name of a volume command, in a command that only reads it.
    "rg lvremove",
    "git checkout -b fix/lvremove",
    "git commit -m \"$(cat <<'EOF'\nfix: zfs destroy tank/data stops\nEOF\n)\"",
    "git reset --hard; git commit -am \"$(cat <<'EOF'\nfix: lvremove -f vg0/data stops\nEOF\n)\"",
]

RUNS = [
    "ls -la",
    "git status",
    # A volume command that is only written down, after a cleanup that guarding
    # lets run.
    "rm -rf dist && cat > teardown.sh <<'EOF'\nzfs destroy -r tank/test\nEOF",
    "rm -rf dist && git commit -F - <<'EOF'\nfix: stop zfs destroy on observe\nEOF",
    "rm -rf dist && gh pr create --title x --body-file - <<'EOF'\nstops zfs destroy tank\nEOF",
    "rm -rf dist && cat > t.sh <<'EOF'\nlvremove -f vg0/test\nEOF\nswift test",
    "rm -rf dist && cat >> CHANGELOG.md <<'EOF'\n- zfs destroy stops\nEOF\nsed -n 1,20p CHANGELOG.md",
]


def settings() -> dict:
    now = int(time.time())
    return {
        "observe on this agent": {"hosts": {"claude": "observe"}},
        "observe on every agent": {"mode": "observe"},
        "paused": {"pause": {"from": now - 60, "until": now + 1200}},
    }


def main() -> int:
    check = Checks()
    home = ProofHome(sys.argv[1] if len(sys.argv) > 1 else ".build/debug")

    def ask_all(mode: str, stops: list, runs: list) -> None:
        for command in stops:
            check("%s stops: %s" % (mode, command), home.ask(command).startswith("stopped"))
        for command in runs:
            answer = home.ask(command)
            check("%s runs: %s" % (mode, command), answer == "allow", answer=answer[:200])

    try:
        home.make_project({"README.md": "x\n", "dist/a.js": "x\n"})
        home.start_rvd()
        ask_all("guarding", STOPS + RUNS_ONLY_HERE, RUNS)
        for mode, guard in settings().items():
            os.chmod(home.write(".config/rv/config.json", json.dumps({"guard": guard})), 0o600)
            ask_all(mode, STOPS, RUNS_ONLY_HERE + RUNS)
        os.chmod(home.write(".config/rv/config.json", json.dumps({"guard": {"observe": "all"}})), 0o600)
        ask_all("rv observe on", [], STOPS + RUNS_ONLY_HERE + RUNS)
    finally:
        home.close()
    check.leaves_out("the owner's own commands that turn it on")
    return check.finish()


if __name__ == "__main__":
    sys.exit(main())
