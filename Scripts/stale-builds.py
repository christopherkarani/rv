#!/usr/bin/env python3
"""Scripts/stale-builds.py [--days N] [--delete]
Scripts/stale-builds.py --self-test

Lists the build output of every worktree of this repository, with its size
and age. A worktree's output is 5 to 20 GB and stays until someone removes
it, which has filled the disk more than once.

  --days N   count output as stale when nothing was built for N days (default 3)
  --delete   remove the stale output

It removes only what the compiler wrote (`.build/out` and the older
`.build/<triple>` folders). Logs, downloaded packages and everything else in
`.build` stay, so the next build there is a full one but loses nothing. The
worktree you run it from is never touched, nor one that is building now or
has a program running from its output.
"""
import argparse
import fcntl
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

TRIPLE = re.compile(r"^(arm64|aarch64|x86_64)-[a-z]+-(macosx|linux)")
DAY = 86400


def worktrees(start: Path) -> list[Path]:
    text = subprocess.run(
        ["git", "-C", str(start), "worktree", "list", "--porcelain", "-z"],
        check=True, capture_output=True).stdout
    fields = [os.fsdecode(field) for field in text.split(b"\0")]
    return [Path(field.removeprefix("worktree ")) for field in fields if field.startswith("worktree ")]


def outputs(tree: Path) -> list[Path]:
    """Compiler output of the package and of the packages under Packages/."""
    found = []
    for build in [tree / ".build", *sorted(tree.glob("Packages/*/.build"))]:
        if build.is_symlink() or not build.is_dir():
            continue
        found += [path for path in sorted(build.iterdir())
                  if (path.name == "out" or TRIPLE.match(path.name)) and path.is_dir() and not path.is_symlink()]
    return found


def last_build(output: Path) -> float:
    """The newest time on the output's top two levels and the files beside it."""
    paths = [output.parent, *output.parent.iterdir(), *output.glob("*"), *output.glob("*/*")]
    return max((path.lstat().st_mtime for path in paths if os.path.lexists(path)), default=time.time())


def running_programs() -> str:
    return subprocess.run(["ps", "-axo", "command"], check=True, capture_output=True, text=True, errors="replace").stdout


def busy(output: Path, programs: str) -> bool:
    if f"{output}/" in programs or f"{output.resolve()}/" in programs or f"{output.parent}/" in programs:
        return True
    lock = output.parent / ".lock"
    if not lock.exists():
        return False
    with open(lock) as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
    return False


def size(path: Path) -> int:
    out = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True).stdout
    return int(out.split()[0]) * 1024 if out else 0


def sweep(here: Path, days: float, delete: bool) -> int:
    current = Path(subprocess.run(["git", "-C", str(here), "rev-parse", "--show-toplevel"],
                                  check=True, capture_output=True, text=True).stdout.rstrip("\n")).resolve()
    stale_bytes = failures = 0
    found = [(tree, output) for tree in worktrees(here) for output in outputs(tree)]
    with ThreadPoolExecutor(4) as pool:
        for (tree, output), bytes_used in zip(found, pool.map(size, (output for _, output in found))):
            age = (time.time() - last_build(output)) / DAY
            if tree.resolve() == current:
                state = "this worktree"
            elif age < days:
                state = "recent"
            elif busy(output, running_programs()):
                state = "in use"
            else:
                state = "stale"
            if state == "stale":
                stale_bytes += bytes_used
                if delete:
                    try:
                        shutil.rmtree(output)
                        state = "removed"
                    except OSError as error:
                        state = f"not removed ({error})"
                        failures += 1
            print(f"{bytes_used / 1e9:6.1f} GB  {age:5.1f} days  {state:13}  {output}", flush=True)
    if delete:
        print(f"stale-builds: removed about {stale_bytes / 1e9:.1f} GB" + (f", {failures} failed" if failures else ""))
    else:
        print(f"stale-builds: {stale_bytes / 1e9:.1f} GB stale, --delete removes it")
    return 1 if failures else 0


def self_test() -> None:
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "main"
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-C", str(root)]
        root.mkdir()
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        old = time.time() - 10 * DAY

        def build(tree: Path, age: float) -> Path:
            (tree / ".build/out/Products").mkdir(parents=True)
            (tree / ".build/checkouts").mkdir()
            (tree / ".build/test.log").write_text("evidence")
            (tree / ".build/.lock").write_text("")
            for path in [*tree.glob(".build/**/*"), tree / ".build"]:
                os.utime(path, (age, age))
            return tree / ".build/out"

        kept = {"here": build(root, old)}
        for name, age in (("stale", old), ("recent", time.time()), ("building", old), ("linked", old)):
            tree = root.parent / name
            subprocess.run([*git, "worktree", "add", "-q", "--detach", str(tree)], check=True)
            kept[name] = build(tree, age)
        # Output reached through a link belongs to someone else.
        elsewhere = root.parent / "elsewhere"
        (root.parent / "linked/.build").rename(elsewhere)
        (root.parent / "linked/.build").symlink_to(elsewhere)
        stale = kept.pop("stale")
        with open(kept["building"].parent / ".lock") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            assert sweep(root, 3, delete=False) == 0
            assert stale.exists(), "listing removed something"
            assert sweep(root, 3, delete=True) == 0
        assert not stale.exists()
        assert (stale.parent / "test.log").read_text() == "evidence"
        assert (stale.parent / "checkouts").is_dir()
        for name, output in kept.items():
            assert output.is_dir(), f"{name} was removed"
        assert busy(kept["here"], f"{kept['here']}/Products/Debug/rvd --serve\n")
    print("stale-builds: self-test passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--days", type=float, default=3)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        self_test()
    else:
        sys.exit(sweep(Path.cwd(), options.days, options.delete))
