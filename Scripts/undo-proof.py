#!/usr/bin/env python3
"""Real-binary proof that `rv undo` gives back what an agent's command took (UNDO-01).

Usage: Scripts/undo-proof.py [BIN-DIR]   (default .build/debug)

Each case gets a throwaway home with rv installed and its own rvd, a git
repository with committed, unsaved, untracked and ignored files, and then
what really happens: rv is asked about the command as Claude Code's hook
asks, the command runs, and a person types `rv undo` at a terminal and
answers y. Every file must hold again what it held before. A command that
takes nothing must leave no copy, and a delete outside the project must be
stopped, so an rv that lets everything run cannot pass.
One JSON line per check; exit 0 when every check passed. About 20 seconds.
"""
from __future__ import annotations

import os
import shutil
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from proof_home import Checks, ProofHome, ROOT  # noqa: E402

PROJECT = {
    "README.md": "# proof\n", "src/main.py": "print('hello')\n", "src/util.py": "x = 1\n",
    "notes.txt": "first\n", ".gitignore": "*.db\nbuild/\n",
}
# (what the agent runs, the tool it needs)
TAKES = [
    ("rm -rf src", None),
    ("rm notes.txt local.db", None),
    ("cd src && rm main.py", None),
    ("echo gone > notes.txt", None),
    ("cp README.md notes.txt", None),
    ("sed -i d src/main.py", None),
    ("git worktree remove --force wt", None),
    ("python3 -c \"open('notes.txt', 'w').close()\"", "python3"),
    ("rsync -a --delete other/ src/", "rsync"),
]
TAKES_NOTHING = ["ls -la", "git status", "echo hi > brand-new.txt", "mkdir -p out"]
BRANCH = "git branch -D saved"
RESET = "git reset -q --hard HEAD~1"
WATCH = '{"guard": {"hosts": {"claude": "observe"}}}\n'


def fill(place: ProofHome) -> dict:
    """A project as it is halfway through some work; what it holds."""
    place.make_project(PROJECT)
    place.write("project/src/main.py", "print('hello')\nprint('not saved yet')\n")
    place.write("project/draft.md", "nobody has this\n")
    place.write("project/local.db", "rows\n")
    place.write("project/other/main.py", "someone else's\n")
    place.run(["git", "worktree", "add", "-q", "wt", "-b", "aside"], check=True)
    place.write("project/wt/notes.txt", "only in the worktree\n")
    return place.files(place.project)


def case(check: Checks, bin_dir: str, name: str, body) -> None:
    place = ProofHome(bin_dir)
    try:
        before = fill(place)
        place.start_rvd()
        body(place, before)
    except (OSError, RuntimeError) as error:
        check(name, False, error=repr(error))
    finally:
        place.close()


def undoes(check: Checks, bin_dir: str, command: str) -> None:
    def body(place: ProofHome, before: dict) -> None:
        said = place.ask(command)
        place.run(["/bin/bash", "-c", command])
        taken = [name for name, text in before.items() if place.files(place.project).get(name) != text]
        code, shown = place.rv_at_a_terminal("undo")
        after = place.files(place.project)
        lost = [name for name, text in before.items() if after.get(name) != text]
        check("rv undo gives back what `%s` took" % command, said == "allow" and taken and code == 0 and not lost,
              rv=said, taken=taken, lost=lost, exit=code, shown=shown[-600:])
    case(check, bin_dir, command, body)


def branch(check: Checks, bin_dir: str) -> None:
    def body(place: ProofHome, before: dict) -> None:
        for step in (["git", "stash", "-q", "-u"], ["git", "checkout", "-q", "-b", "saved"], ["git", "commit", "-q", "--allow-empty", "-m", "only here"],
                     ["git", "checkout", "-q", "feature"], ["git", "stash", "pop", "-q"]):
            place.run(step, check=True)
        commit = place.run(["git", "rev-parse", "saved"], check=True).stdout.strip()
        said = place.ask(BRANCH)
        place.run(["/bin/bash", "-c", BRANCH])
        gone = place.run(["git", "rev-parse", "--verify", "-q", "saved"]).returncode != 0
        code, shown = place.rv_at_a_terminal("undo")
        held = place.run(["git", "for-each-ref", "--contains", commit, "--format=%(refname:short)", "refs/heads"]).stdout.split()
        check("rv undo gives back a branch `%s` deleted" % BRANCH, said == "allow" and gone and code == 0 and held != [],
              rv=said, gone=gone, exit=code, branches=held, shown=shown[-600:])
    case(check, bin_dir, BRANCH, body)


def reset(check: Checks, bin_dir: str) -> None:
    """rv stops `git reset --hard`. With the owner's yes, here an agent rv only watches, it runs and is kept."""
    def body(place: ProofHome, before: dict) -> None:
        stopped = place.ask(RESET)
        check("`%s` is stopped" % RESET, stopped.startswith("stopped"), rv=stopped)
        place.write(".config/rv/config.json", WATCH)
        place.run(["git", "commit", "-q", "--allow-empty", "-m", "second"], check=True)
        commit = place.run(["git", "rev-parse", "HEAD"], check=True).stdout
        said = place.ask(RESET)
        place.run(["/bin/bash", "-c", RESET])
        moved = place.run(["git", "rev-parse", "HEAD"]).stdout != commit
        code, shown = place.rv_at_a_terminal("undo")
        after = place.files(place.project)
        lost = [name for name, text in before.items() if after.get(name) != text]
        back = place.run(["git", "rev-parse", "HEAD"]).stdout == commit
        check("rv undo gives back the branch and the unsaved work `%s` took" % RESET,
              said == "allow" and moved and code == 0 and back and not lost,
              rv=said, moved=moved, lost=lost, back=back, exit=code, shown=shown[-600:])
    case(check, bin_dir, RESET, body)


def controls(check: Checks, bin_dir: str) -> None:
    def body(place: ProofHome, before: dict) -> None:
        for command in TAKES_NOTHING:
            said = place.ask(command)
            listed = place.rv("undo", "--list").stdout
            copies = os.path.join(place.home, ".config", "rv", "undo")
            kept = [name for name in (os.listdir(copies) if os.path.isdir(copies) else []) if not name.startswith(".")]
            check("`%s` runs and leaves no copy" % command, said == "allow" and kept == [], rv=said, kept=kept, listed=listed[-300:])
        place.write("Documents/tax.txt", "tax\n")
        said = place.ask("rm -rf ~/Documents")
        check("a delete outside the project is stopped", said.startswith("stopped"), rv=said)
        done = place.rv("undo")
        check("rv undo with nothing to give back says so and changes nothing",
              done.returncode == 0 and place.files(place.project) == before, exit=done.returncode, shown=done.stdout[-300:])
    case(check, bin_dir, "controls", body)


def main() -> int:
    bin_dir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, ".build", "debug")
    check = Checks()
    for command, tool in TAKES:
        if tool and shutil.which(tool) is None:
            check("%s is here for `%s`" % (tool, command), False)
            continue
        undoes(check, bin_dir, command)
    branch(check, bin_dir)
    reset(check, bin_dir)
    controls(check, bin_dir)
    return check.finish()


if __name__ == "__main__":
    sys.exit(main())
