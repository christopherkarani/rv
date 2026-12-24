#!/usr/bin/env python3
"""Scripts/stale-builds.py [--days N] [--delete]
Scripts/stale-builds.py --self-test

Lists the build output of every worktree of this repository, with its size
and age. A package's output takes 1 to 10 GB and stays until someone removes
it, which has filled the disk more than once.

  --days N   count output as stale when nothing was built for N days (default 3)
  --delete   remove the stale output

It removes only what the compiler wrote (`.build/out` and the older
`.build/<triple>` folders). Logs, downloaded packages and everything else in
`.build` stay, so the next build there is a full one but loses nothing. It
never touches the worktree you run it from, a worktree git has locked, output
reached through a link, or output that is being built or has a program
running from it. It holds SwiftPM's own lock while it removes, so a build
started meanwhile waits, unless it has another TMPDIR.
"""
import argparse
import contextlib
import fcntl
import math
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
    """Every worktree git still knows, without the locked and missing ones."""
    text = subprocess.run(
        ["git", "-C", str(start), "worktree", "list", "--porcelain", "-z"],
        check=True, capture_output=True).stdout
    found = []
    for record in os.fsdecode(text).split("\0\0"):
        fields = record.strip("\0").split("\0")
        words = {field.split(" ", 1)[0] for field in fields}
        if fields[0].startswith("worktree ") and not words & {"bare", "locked", "prunable"}:
            found.append(Path(fields[0].removeprefix("worktree ")))
    return found


def outputs(tree: Path) -> list[Path]:
    """Compiler output of the package and of the packages under Packages/."""
    found = []
    for build in [tree / ".build", *sorted(tree.glob("Packages/*/.build"))]:
        # A link at any level leads to something this worktree does not own.
        if not build.is_dir() or build.resolve() != tree.resolve() / build.relative_to(tree):
            continue
        found += [path for path in sorted(build.iterdir())
                  if (path.name == "out" or TRIPLE.match(path.name)) and path.is_dir() and not path.is_symlink()]
    return found


def days_since_build(output: Path) -> float:
    """From the newest time on the output's top two levels and the files beside it."""
    paths = [output.parent, *output.parent.iterdir(), *output.glob("*"), *output.glob("*/*")]
    return (time.time() - max(path.lstat().st_mtime for path in paths)) / DAY


def lock_path(build: Path) -> Path:
    """The file SwiftPM locks while it uses `build` (SwiftCommandState.swift)."""
    return Path(tempfile.gettempdir()) / ("_".join(["", *build.resolve().parts[1:]]).replace(":", "_") + ".lock")


@contextlib.contextmanager
def swiftpm_lock(build: Path):
    """Yields whether the lock was free; holds it until the end of the block."""
    with open(lock_path(build), "a") as file:
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            yield False
            return
        yield owner_is_gone(build / ".lock")


def owner_is_gone(pid_file: Path) -> bool:
    """SwiftPM writes its pid to `.build/.lock`. This catches a build that has
    another TMPDIR and so another lock."""
    try:
        pid = int(pid_file.read_text())
    except (FileNotFoundError, ValueError):
        return True
    command = subprocess.run(["ps", "-o", "command=", "-p", str(pid)], capture_output=True, text=True).stdout
    return "swift" not in command


def running_files() -> str:
    """Real paths of every running program, and every command line."""
    lsof = subprocess.run(["lsof", "-n", "-P", "-w", "-d", "txt", "-Fn"],
                          capture_output=True, text=True, errors="replace").stdout
    if not lsof:
        raise OSError("lsof listed no running programs")
    commands = subprocess.run(["ps", "-axo", "command"], check=True, capture_output=True, text=True, errors="replace").stdout
    return lsof + commands


def in_use(output: Path, running: str) -> bool:
    # Ignoring case, as macOS does: git may spell a folder another way.
    return any(f"{path}/".casefold() in running.casefold() for path in {output.parent, output.parent.resolve()})


def size(path: Path) -> int:
    out = subprocess.run(["du", "-sk", str(path)], capture_output=True, text=True).stdout
    return int(out.split()[0]) * 1024 if out else 0


def state_of(output: Path, days: float, running: str, delete: bool) -> str:
    if days_since_build(output) < days:
        return "recent"
    if in_use(output, running):
        return "in use"
    with swiftpm_lock(output.parent) as free:
        if not free:
            return "in use"
        # A build may have ended between the first look and the lock.
        if days_since_build(output) < days:
            return "recent"
        if not delete:
            return "stale"
        # Earlier removals took time, so a program may have started since.
        if in_use(output, running_files()):
            return "in use"
        shutil.rmtree(output)
        return "removed"


def sweep(here: Path, days: float, delete: bool) -> int:
    current = Path(subprocess.run(["git", "-C", str(here), "rev-parse", "--show-toplevel"],
                                  check=True, capture_output=True, text=True).stdout.rstrip("\n")).resolve()
    found, failed = [], 0
    for tree in worktrees(here):
        try:
            found += [(tree, output) for output in outputs(tree)]
        except OSError as error:
            print(f"stale-builds: skipped {tree}: {error}", file=sys.stderr)
            failed += 1
    with ThreadPoolExecutor(4) as pool:
        sizes = list(pool.map(size, (output for _, output in found)))
    running = running_files()
    total = 0
    for (tree, output), bytes_used in zip(found, sizes):
        try:
            state = "this worktree" if tree.samefile(current) else state_of(output, days, running, delete)
        except OSError as error:
            state = f"skipped: {error}"
            failed += 1
        if state in ("stale", "removed"):
            total += bytes_used
        print(f"{bytes_used / 1e9:6.1f} GB  {state:13}  {output}", flush=True)
    print(f"stale-builds: removed about {total / 1e9:.1f} GB" if delete
          else f"stale-builds: {total / 1e9:.1f} GB stale, --delete removes it")
    return 1 if failed else 0


def number_of_days(text: str) -> float:
    days = float(text)
    if not math.isfinite(days) or days < 0:
        raise argparse.ArgumentTypeError("needs a number of days, 0 or more")
    return days


def self_test() -> None:
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve() / "main"
        tempfile.tempdir = str(root.parent)  # keeps the lock files in the folder too
        git = ["git", "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false", "-C", str(root)]
        root.mkdir()
        # SwiftPM's Lock.swift turns both / and : into _.
        assert lock_path(Path("/nowhere/a:b/.build")).name == "_nowhere_a_b_.build.lock"
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "x"], check=True)
        old = time.time() - 10 * DAY
        # Bash runs under any name; Ubuntu's `sleep` refuses to.
        shell, wait = "/bin/bash", ["-c", "read -r line"]

        def build(package: Path, age: float) -> Path:
            (package / ".build/out/Products").mkdir(parents=True)
            (package / ".build/checkouts").mkdir()
            (package / ".build/test.log").write_text("evidence")
            shutil.copy(shell, package / ".build/out/Products/tool")
            for path in [*package.glob(".build/**/*"), package / ".build"]:
                os.utime(path, (age, age))
            return package / ".build/out"

        kept = {"here": build(root, old)}
        for name in ("stale", "recent", "building", "other-tmpdir", "running", "linked", "locked", "edited"):
            tree = root.parent / name
            subprocess.run([*git, "worktree", "add", "-q", "--detach", str(tree)], check=True)
            if name != "edited":
                kept[name] = build(tree, time.time() if name == "recent" else old)
        subprocess.run([*git, "worktree", "lock", str(root.parent / "locked")], check=True)
        # Output reached through a link belongs to someone else.
        elsewhere = root.parent / "elsewhere"
        (root.parent / "linked/.build").rename(elsewhere)
        (root.parent / "linked/.build").symlink_to(elsewhere)
        kept["package"] = build(root.parent / "package", old)
        (root.parent / "edited/Packages").mkdir()
        (root.parent / "edited/Packages/package").symlink_to(root.parent / "package")
        # A process called swift that built with another TMPDIR.
        swift = root.parent / "swift-build"
        swift.symlink_to(shell)
        other = subprocess.Popen([swift, *wait], stdin=subprocess.PIPE)
        pid_file = kept["other-tmpdir"].parent / ".lock"
        pid_file.write_text(str(other.pid))
        for path in (pid_file, pid_file.parent):
            os.utime(path, (old, old))
        # A program started by a relative path does not name its worktree.
        if sys.platform == "darwin":
            subprocess.run(["codesign", "-f", "-s", "-", str(kept["running"] / "Products/tool")], check=True, capture_output=True)
            for path in [*kept["running"].rglob("*"), kept["running"]]:
                os.utime(path, (old, old))
        tool = subprocess.Popen(["./tool", *wait], cwd=kept["running"] / "Products", stdin=subprocess.PIPE)
        stale = kept.pop("stale")
        try:
            with swiftpm_lock(kept["building"].parent) as free:
                assert free
                assert sweep(root, 3, delete=False) == 0
                assert stale.exists(), "listing removed something"
                assert sweep(root, 3, delete=True) == 0
        finally:
            other.kill()
            tool.kill()
        assert not stale.exists()
        assert (stale.parent / "test.log").read_text() == "evidence"
        assert (stale.parent / "checkouts").is_dir()
        for name, output in kept.items():
            assert (output / "Products/tool").exists(), f"{name} was removed"
        for text in ("nan", "-1", "inf"):
            try:
                number_of_days(text)
            except argparse.ArgumentTypeError:
                continue
            raise AssertionError(f"--days {text} was accepted")
    print("stale-builds: self-test passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--days", type=number_of_days, default=3)
    parser.add_argument("--delete", action="store_true")
    parser.add_argument("--self-test", action="store_true")
    options = parser.parse_args()
    if options.self_test:
        self_test()
    else:
        sys.exit(sweep(Path.cwd(), options.days, options.delete))
