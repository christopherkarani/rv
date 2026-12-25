#!/usr/bin/env python3
"""Times the ways a Mac can clone a folder of 20,000 small files.

    python3 rust/release/mac-check/clones.py [how many files]

`rv undo` clones one file after another. This says what other ways would gain:
no chmod, several at once, and one clone of the whole folder. It works in a
folder of its own in the home folder, which it deletes at its end, and takes
about a minute. The first line says how busy the Mac is; above 4 the numbers
say little.
"""

import ctypes
import os
import shutil
import sys
import tempfile
import time

NOFOLLOW, NOOWNERCOPY = 1, 2


def main():
    if sys.platform != "darwin":
        sys.exit("Only a Mac has clonefile.")
    count = int(sys.argv[1]) if len(sys.argv) > 1 else 20_000
    system = ctypes.CDLL(None, use_errno=True)

    def check(result, what):
        if result != 0:
            raise OSError(ctypes.get_errno(), f"{what}: {os.strerror(ctypes.get_errno())}")

    def one_by_one(names, to, chmod):
        folder = os.open(to, os.O_RDONLY)
        for number, name in names:
            file = os.open(name, os.O_RDONLY | os.O_NOFOLLOW)
            os.fstat(file)
            new = str(number)
            check(system.fclonefileat(file, folder, new.encode(), NOOWNERCOPY), "fclonefileat")
            if chmod:
                os.chmod(new, 0o600, dir_fd=folder)
            os.listxattr(name) if hasattr(os, "listxattr") else None
            os.close(file)
        os.close(folder)

    def at_once(names, to, many):
        # Processes, because Python runs only one thread at a time.
        children = []
        for part in range(many):
            child = os.fork()
            if child == 0:
                try:
                    one_by_one(names[part::many], to, False)
                    os._exit(0)
                finally:
                    os._exit(1)
            children.append(child)
        if any([os.waitpid(child, 0)[1] for child in children]):
            raise OSError("a part of it failed")

    def whole(source, to):
        path = os.path.join(to, "all").encode()
        check(system.clonefile(source.encode(), path, NOFOLLOW | NOOWNERCOPY), "clonefile")

    print("busy:", " ".join(f"{load:.1f}" for load in os.getloadavg()))
    root = tempfile.mkdtemp(prefix=".rv-clones-", dir=os.path.expanduser("~"))
    try:
        source = os.path.join(root, "source")
        names = []
        for number in range(count):
            folder = os.path.join(source, f"{number // 100:04}")
            if number % 100 == 0:
                os.makedirs(folder)
            names.append((number, os.path.join(folder, str(number))))
            with open(names[-1][1], "wb") as file:
                file.write(b"x" * (200 + number % 3000))
        ways = {
            "one by one, with chmod (as now)": lambda to: one_by_one(names, to, True),
            "one by one": lambda to: one_by_one(names, to, False),
            "4 at once": lambda to: at_once(names, to, 4),
            "8 at once": lambda to: at_once(names, to, 8),
            "the whole folder at once": lambda to: whole(source, to),
        }
        best = {}
        for turn in range(3):
            for name, way in ways.items():
                to = os.path.join(root, "copy")
                os.mkdir(to, 0o700)
                start = time.monotonic()
                way(to)
                took = time.monotonic() - start
                best[name] = min(took, best.get(name, took))
                shutil.rmtree(to)
        for name, took in best.items():
            print(f"{took * 1000:7.0f} ms  {took / count * 1e6:5.0f} µs a file  {name}")
    finally:
        shutil.rmtree(root)


if __name__ == "__main__":
    main()
