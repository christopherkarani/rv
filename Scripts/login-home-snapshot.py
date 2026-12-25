#!/usr/bin/env python3
"""Did a proof run write into the login home?

    login-home-snapshot.py save  LOGIN_HOME SNAPSHOT
    login-home-snapshot.py check LOGIN_HOME SNAPSHOT   # exit 1 names what changed

For the proofs that run rv under a throwaway HOME (host-attach-proof.sh,
host-oracle.sh). It records what `rv setup` writes: whether each agent's
folder is there, and the content of each settings file and of rv's own files
and folders inside. Not every file in those folders: an agent working on
this machine meanwhile writes its own logs and sessions there. The paths are
those of RVWiringPaths and PiPackage in RVDomain.
"""
import hashlib
import json
import os
import sys

FOLDERS = [
    ".claude", ".codex", ".config/muse", ".config/opencode", ".cursor", ".gemini", ".grok", ".hermes",
    ".openclaw", ".pi",
]
# A folder here is read whole.
WRITTEN = [
    ".agents/skills/rv",
    ".claude/hooks/rv-guard.py", ".claude/settings.json", ".claude/skills/rv",
    ".codex/config.toml", ".codex/hooks.json", ".codex/hooks/rv-guard.py",
    ".config/muse/rv-hooks.json", ".config/muse/settings.json",
    ".config/opencode/opencode.json", ".config/opencode/plugins", ".config/opencode/rv-guard-tui-ask",
    ".config/opencode/skills/rv",
    ".config/rv/config.json",
    ".cursor/hooks.json", ".cursor/hooks/rv-guard.py",
    ".gemini/config/hooks.json", ".gemini/config/hooks/rv-guard.py", ".gemini/settings.json",
    ".grok/hooks",
    ".hermes/config.yaml", ".hermes/plugins/rv-guard",
    ".openclaw/extensions/rv-guard", ".openclaw/openclaw.json",
    ".pi/agent/extensions/rv", ".pi/agent/extensions/rv-guard.ts", ".pi/agent/settings.json",
]


def state(path):
    if os.path.islink(path):
        return "link " + os.readlink(path)
    if os.path.isdir(path):
        return "folder"
    if not os.path.exists(path):
        return None
    try:
        with open(path, "rb") as handle:
            return "file " + hashlib.sha256(handle.read()).hexdigest()
    except OSError as error:
        return "unreadable %s" % error.errno


def snapshot(login):
    found = {}
    for rel in FOLDERS + WRITTEN:
        found[rel] = state(os.path.join(login, rel))
    for rel in WRITTEN:
        for folder, folders, files in os.walk(os.path.join(login, rel)):
            for name in folders + files:
                path = os.path.join(folder, name)
                found[os.path.relpath(path, login)] = state(path)
    return {rel: value for rel, value in found.items() if value is not None}


def main():
    if len(sys.argv) != 4 or sys.argv[1] not in ("save", "check"):
        sys.exit(__doc__)
    login, path = sys.argv[2], sys.argv[3]
    now = snapshot(login)
    if sys.argv[1] == "save":
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(now, handle, sort_keys=True)
        return 0
    with open(path, encoding="utf-8") as handle:
        before = json.load(handle)
    changed = ["%s %s" % ("created" if rel not in before else "deleted" if rel not in now else "rewrote", rel)
               for rel in sorted(before.keys() | now.keys()) if before.get(rel) != now.get(rel)]
    print("\n".join(changed), end="\n" if changed else "", file=sys.stderr)
    return 1 if changed else 0


if __name__ == "__main__":
    sys.exit(main())
