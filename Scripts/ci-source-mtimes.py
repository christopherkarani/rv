#!/usr/bin/env python3
"""Scripts/ci-source-mtimes.py save|restore FILE
Scripts/ci-source-mtimes.py --self-test

Lets a build restored from the CI cache count as up to date.

SwiftPM decides what to rebuild by file time. A fresh checkout stamps every
file with the time of the checkout, so a restored `.build` looked stale in
full and each PR compiled the whole package again.

  save     after a build, write each tracked file's git blob and mtime
  restore  after a checkout, give a file its saved mtime back, only when its
           blob is the one that was built

A changed or new file keeps the checkout's time, so it is rebuilt. A file
with uncommitted changes is never saved or restored. A missing or unreadable
FILE restores nothing: the build is then slower, not wrong.
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path


def git(*args: str) -> list[str]:
    out = subprocess.run(["git", *args], check=True, capture_output=True).stdout
    return [os.fsdecode(part) for part in out.split(b"\0") if part]


def clean_blobs() -> dict[str, str]:
    """Path to blob, for each regular tracked file that matches the index."""
    subprocess.run(["git", "update-index", "-q", "--refresh"], check=False, stdout=subprocess.DEVNULL)
    dirty = set(git("diff", "--name-only", "-z"))
    blobs = {}
    for entry in git("ls-files", "-s", "-z"):
        meta, path = entry.split("\t", 1)
        mode, blob, stage = meta.split()
        if mode.startswith("100") and stage == "0" and path not in dirty:
            blobs[path] = f"{mode} {blob}"
    return blobs


def save(file: Path) -> None:
    times = {path: [blob, os.stat(path).st_mtime_ns] for path, blob in clean_blobs().items()}
    file.parent.mkdir(parents=True, exist_ok=True)
    file.write_text(json.dumps(times))
    print(f"ci-source-mtimes: saved {len(times)} files")


def restore(file: Path) -> None:
    try:
        times = json.loads(file.read_text())
    except (OSError, ValueError) as error:
        print(f"ci-source-mtimes: nothing to restore ({error})")
        return
    restored = 0
    blobs = clean_blobs()
    for path, blob in blobs.items():
        built = times.get(path)
        if built and built[0] == blob:
            os.utime(path, ns=(built[1], built[1]))
            restored += 1
    print(f"ci-source-mtimes: {restored} of {len(blobs)} files are as they were built")


def self_test() -> int:
    with tempfile.TemporaryDirectory() as temp:
        os.chdir(temp)
        git("init", "-q")
        for name in ("same", "changed", "edited"):
            Path(name).write_text("one")
        git("add", ".")
        built = 1_000_000_000_000_000_001
        for name in ("same", "changed", "edited"):
            os.utime(name, ns=(built, built))
        file = Path(temp, "build", "times.json")
        save(file)
        # The next checkout: every file is new, and one has another content
        # of the same length.
        Path("changed").write_text("two")
        for name in ("same", "changed", "edited", "added"):
            Path(name).touch()
        git("add", ".")
        Path("edited").write_text("1.5")
        restore(file)
        got = {name: os.stat(name).st_mtime_ns == built for name in ("same", "changed", "edited", "added")}
        want = {"same": True, "changed": False, "edited": False, "added": False}
        restore(Path(temp, "missing.json"))
        os.chdir("/")
    if got != want:
        print(f"ci-source-mtimes self-test: restored {got}, expected {want}", file=sys.stderr)
        return 1
    print("ci-source-mtimes self-test: ok")
    return 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    if len(sys.argv) != 3 or sys.argv[1] not in ("save", "restore"):
        print((__doc__ or "").splitlines()[0], file=sys.stderr)
        return 2
    os.chdir(Path(__file__).resolve().parent.parent)
    (save if sys.argv[1] == "save" else restore)(Path(sys.argv[2]))
    return 0


if __name__ == "__main__":
    sys.exit(main())
