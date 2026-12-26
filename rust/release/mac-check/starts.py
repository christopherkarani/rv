#!/usr/bin/env python3
"""How long a box takes to start and to end, with one build of rv or more in
turn, so that a busy computer slows all of them down alike.

    python3 rust/release/mac-check/starts.py [--times 5] folder [folder …]

Each folder has bin/rv and lib/rv-linux. Everything it makes is in one folder
in /tmp, which it deletes at its end, as check.py does.
"""

import argparse
import os
import pathlib
import re
import shutil
import statistics

from check import UP, Rv, World, told


def takes_place(world, release):
    for name in ("bin/rv", "lib/rv-linux"):
        new = world.root / f"{name}.new"
        shutil.copy(release / name, new)
        new.rename(world.root / name)


def rows(agent):
    """The seconds that rv itself gives, by row."""
    found = re.findall(r"^\S (\w+) .*?([\d.]+)s\s*$", agent.text(), re.M)
    return " ".join(f"{name} {seconds}" for name, seconds in found)


def main():
    asked = argparse.ArgumentParser()
    asked.add_argument("--times", type=int, default=5)
    asked.add_argument("folders", nargs="+", type=pathlib.Path)
    asked = asked.parse_args()
    releases = [folder.resolve() for folder in asked.folders]
    world = World(releases[0])
    took = {release: [] for release in releases}
    try:
        world.agent()
        # The first start gets the engine and the image.
        for turn in range(asked.times + 1):
            for release in releases if turn else releases[:1]:
                takes_place(world, release)
                agent = Rv(world, "claude", "terminal")
                up = agent.sees(UP, 60 if turn else 900)
                # This agent ends when its window has changed and Ctrl-C came.
                agent.resize(40, 120)
                agent.read(0.5)
                agent.type(b"\x03")
                typed = agent.took()
                agent.end(60)
                ended = agent.ended - typed
                if turn and up:
                    took[release].append((up, ended))
                print(f"{'first' if not turn else turn} {release.name:<24} up {up or 0:5.1f}s  end {ended:5.1f}s"
                      f"  load {os.getloadavg()[0]:.0f}  {rows(agent)}", flush=True)
    finally:
        told(world.clean_up(), "cleaned up", None)
    for release, all_of_it in took.items():
        if all_of_it:
            up, end = (statistics.median(one) for one in zip(*all_of_it))
            print(f"{release.name:<24} median up {up:.1f}s, end {end:.1f}s, of {len(all_of_it)}")


if __name__ == "__main__":
    main()
