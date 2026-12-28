"""Makes OpenCode's database ready for the box that starts now.

A new one begins as a copy of the one used last, so the sign-ins and the chats
are there. Nothing in it is looked at. The other one may be in use by another
box, so it is only read, and never opened as a database: this computer does
not see that one's locks.

A chat that was at work when its box ended would go on by itself, in this
project instead of its own. So nothing is left at work.
"""

import os
import shutil
import sqlite3
import sys

AT_WORK = {
    "session_v2": "UPDATE session_v2 SET time_suspended = NULL, resume_attempts = 0, doorbell = 0"
    " WHERE time_suspended IS NOT NULL OR resume_attempts <> 0 OR doorbell <> 0",
    "session_inbox": "UPDATE session_inbox SET wake_on_restart = 0 WHERE wake_on_restart <> 0",
    "job": "DELETE FROM job",
}
# It would run once in each of the two.
ONLY_ONE = {"automation": "DELETE FROM automation"}


def settle(path, all_of_it):
    base = sqlite3.connect(path, timeout=5)
    there = {name for (name,) in base.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if "session_v2" not in there:
        raise ValueError("another kind of OpenCode")
    with base:
        for table, change in all_of_it.items():
            if table in there:
                base.execute(change)
    base.execute("PRAGMA wal_checkpoint(TRUNCATE)")
    base.close()


def head(path):
    """Changes whenever SQLite begins the file anew."""
    try:
        with open(path, "rb") as file:
            return file.read(32)
    except FileNotFoundError:
        return b""


def copy(source, to):
    """What was written before the copy began is in it. The changes come after
    the database: until they begin anew, all that moved over is still there."""
    for _ in range(9):
        clear(to)
        before = head(source + "-wal")
        shutil.copyfile(source, to)
        if before:
            shutil.copyfile(source + "-wal", to + "-wal")
        if before == head(to + "-wal") == head(source + "-wal"):
            break
    else:
        raise ValueError("it does not hold still")
    base = sqlite3.connect(to)
    if base.execute("PRAGMA quick_check").fetchone() != ("ok",):
        raise ValueError("the copy is not whole")
    base.close()


def clear(path):
    for end in ("", "-wal", "-shm"):
        try:
            os.remove(path + end)
        except FileNotFoundError:
            pass


def touched(path):
    return max(os.path.getmtime(at) for at in (path, path + "-wal") if os.path.exists(at))


def main(own):
    os.umask(0o077)
    if os.path.exists(own):
        settle(own, AT_WORK)
        return
    folder = os.path.dirname(own)
    names = os.listdir(folder) if os.path.isdir(folder) else []
    others = [
        os.path.join(folder, name)
        for name in names
        if name.startswith("opencode") and name.endswith(".db")
    ]
    if not others:
        return
    half = own + ".half"
    try:
        copy(max(others, key=touched), half)
        settle(half, {**AT_WORK, **ONLY_ONE})
        os.rename(half, own)
    finally:
        clear(half)


main(sys.argv[1])
