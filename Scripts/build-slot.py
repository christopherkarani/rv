#!/usr/bin/env python3
"""Scripts/build-slot.py COMMAND [ARG...]
Scripts/build-slot.py --self-test

Runs COMMAND once one of this computer's few build slots is free.

Several agents build in their own worktrees at the same time. Each Swift
build uses every core and several GB, so six at once ran out of memory and
made timing tests fail. A slot is a locked file in the user's cache folder,
so all checkouts share the same slots. macOS and Linux free the lock when
this process ends, however it ends.

Scripts/swift-6.4 uses it for `build` and `test` outside CI.

  RV_BUILD_SLOTS=N   use N slots; 0 turns waiting off
  default            one per 6 cores or 16 GB, whichever gives fewer, at least 1

It never blocks work for good: after 10 minutes of waiting, or if the lock
folder cannot be used, COMMAND runs without a slot.
"""
import fcntl
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HELD = "RV_BUILD_SLOT_HELD"
LONGEST_WAIT = 10 * 60
POLL = 1.0


def slot_count(cores: int, memory_gb: float) -> int:
    asked = os.environ.get("RV_BUILD_SLOTS", "")
    if asked.isdigit():
        return int(asked)
    return max(1, min(cores // 6, round(memory_gb) // 16))


def memory_gb() -> float:
    return os.sysconf("SC_PAGE_SIZE") * os.sysconf("SC_PHYS_PAGES") / 2**30


def slot_folder() -> Path:
    if os.environ.get("RV_BUILD_SLOT_DIR"):
        return Path(os.environ["RV_BUILD_SLOT_DIR"])
    if sys.platform == "darwin":
        return Path.home() / "Library/Caches/rv-build-slots"
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "rv-build-slots"


def try_take(folder: Path, slots: int):
    """An open, locked file, or None when every slot is taken."""
    for number in range(slots):
        file = open(folder / f"slot-{number}", "a")
        try:
            fcntl.flock(file, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return file
        except BlockingIOError:
            file.close()
    return None


def take(folder: Path, slots: int, longest: float = LONGEST_WAIT):
    folder.mkdir(parents=True, exist_ok=True)
    started = time.monotonic()
    told = False
    while True:
        slot = try_take(folder, slots)
        if slot:
            if told:
                say(f"got a build slot after {time.monotonic() - started:.0f} s")
            return slot
        if time.monotonic() - started >= longest:
            say(f"no build slot after {longest / 60:.0f} min, building anyway")
            return None
        if not told:
            say(f"waiting: {slots} Swift build(s) already running on this computer (RV_BUILD_SLOTS=0 skips the wait)")
            told = True
        time.sleep(POLL)


def say(text: str) -> None:
    print(f"build-slot: {text}", file=sys.stderr, flush=True)


def become(command: list[str]) -> None:
    # Python ignores these and an exec would pass that on.
    for number in (signal.SIGPIPE, signal.SIGXFSZ):
        signal.signal(number, signal.SIG_DFL)
    os.execvp(command[0], command)


def run(command: list[str]) -> int:
    slots = slot_count(os.cpu_count() or 1, memory_gb())
    if slots == 0 or os.environ.get(HELD):
        become(command)
    try:
        slot = take(slot_folder(), slots)
    except OSError as error:
        say(f"cannot use build slots ({error}), building anyway")
        slot = None
    if slot is None:
        become(command)
    # This process keeps the lock, not the build: Python does not pass the
    # file on, so a helper the build leaves behind cannot hold the slot.
    with slot:
        # Handlers go in first, so a signal in between is not lost.
        child: list[subprocess.Popen] = []
        early: list[int] = []

        def forward(number, _frame):
            if child:
                child[0].send_signal(number)
            else:
                early.append(number)

        # A signal the caller ignores (nohup) stays ignored. Ctrl-C reaches
        # the build from the terminal, so this process only outlives it.
        for number, action in ((signal.SIGTERM, forward), (signal.SIGHUP, forward), (signal.SIGINT, lambda *_: None)):
            if signal.getsignal(number) != signal.SIG_IGN:
                signal.signal(number, action)
        child.append(subprocess.Popen(command, env={**os.environ, HELD: "1"}))
        for number in early:
            child[0].send_signal(number)
        status = child[0].wait()
    if status < 0:
        # End the way the build did, so a caller sees the same signal.
        if -status != signal.SIGKILL:
            signal.signal(-status, signal.SIG_DFL)
        os.kill(os.getpid(), -status)
    return status


def self_test() -> None:
    os.environ.pop("RV_BUILD_SLOTS", None)
    os.environ.pop(HELD, None)
    assert slot_count(14, 36) == 2
    assert slot_count(4, 8) == 1
    assert slot_count(64, 32) == 2
    with tempfile.TemporaryDirectory() as folder:
        env = {**os.environ, "RV_BUILD_SLOT_DIR": folder, "RV_BUILD_SLOTS": "1"}

        def start(*command: str, **more) -> subprocess.Popen:
            return subprocess.Popen([sys.executable, __file__, *command], env=env, stderr=subprocess.PIPE, text=True, **more)

        def ready(process: subprocess.Popen) -> None:
            assert process.stdout.readline() == "ready\n"

        # The exit status comes through.
        assert start("sh", "-c", "exit 7").wait() == 7
        # One slot: the second build starts only after the first ends.
        first = start("sh", "-c", "echo ready; read line", stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        ready(first)
        second = start("true")
        assert "waiting" in second.stderr.readline()
        assert second.poll() is None
        first.communicate("go\n")
        assert second.wait(timeout=20) == 0
        # A build inside a build does not wait for its own slot.
        assert start(sys.executable, __file__, "true").wait(timeout=20) == 0
        # A signal reaches the build, and the slot is free again.
        third = start("sh", "-c", "echo ready; exec sleep 60", stdout=subprocess.PIPE)
        ready(third)
        third.terminate()
        assert third.wait(timeout=20) == -signal.SIGTERM
        # A process the build leaves running does not keep the slot.
        assert start("sh", "-c", "sleep 5 >/dev/null 2>&1 &").wait(timeout=20) == 0
        after = start("true")
        assert after.wait(timeout=4) == 0 and "waiting" not in after.stderr.read()
        # Waiting ends: the build runs without a slot.
        with try_take(Path(folder), 1):
            assert take(Path(folder), 1, longest=0) is None
        # A folder that cannot be made does not stop the build.
        blocked = Path(folder) / "file"
        blocked.write_text("")
        env["RV_BUILD_SLOT_DIR"] = str(blocked / "slots")
        assert start("true").wait(timeout=20) == 0
    print("build-slot: self-test passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    elif len(sys.argv) < 2:
        sys.exit(__doc__)
    else:
        sys.exit(run(sys.argv[1:]))
