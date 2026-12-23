#!/usr/bin/env python3
"""Summarize rv's box memory log (item 5 of "Lighter rv boxes", 19 Dec 2026).

Reads ~/.config/rv/microvm/box-memory.jsonl (one line a minute per awake
box, written by `rv-microvm hold`) and prints, per agent mix, how much
memory the guest's programs held (anon) apart from file cache. The VM
allowance must cover program memory plus a working cache; file cache above
that is Linux using spare room, not need.

Usage: Scripts/box-memory-report.py [path] [--json]
"""
import json
import os
import sys
from collections import defaultdict


def pct(values, p):
    if not values:
        return 0
    values = sorted(values)
    k = max(0, min(len(values) - 1, round(p / 100 * (len(values) - 1))))
    return values[k]


def at_cap(row):
    """The programs ran into their cgroup limit. Lines from before 23 Dec
    carry no limit_mib. Their limit was containerization's 1,024 MiB default
    until build 36c, then the VM size less 256 MiB, so count them only when
    used sits at one of those two."""
    used = row["usage_mib"]
    limit = row.get("limit_mib")
    if limit is None:
        return any(cap - 2 <= used <= cap for cap in (1024, row["vm_mib"] - 256))
    return used >= limit - 2


def main(argv):
    as_json = "--json" in argv
    paths = [a for a in argv if not a.startswith("--")]
    path = paths[0] if paths else os.path.expanduser("~/.config/rv/microvm/box-memory.jsonl")
    groups = defaultdict(list)
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get("schema") != 1:
                continue
            groups["+".join(row.get("agents") or ["(none)"])].append(row)
    report = []
    for agents, rows in sorted(groups.items()):
        anon = [r["anon_mib"] for r in rows]
        file_ = [r["file_mib"] for r in rows]
        usage = [r["usage_mib"] for r in rows]
        report.append({
            "agents": agents,
            "minutes": len(rows),
            "boxes": len({r["box"] for r in rows}),
            "anon_p50": pct(anon, 50), "anon_p95": pct(anon, 95), "anon_max": max(anon),
            "file_p50": pct(file_, 50), "file_max": max(file_),
            "usage_max": max(usage),
            "vm_mib": max(r["vm_mib"] for r in rows),
            "at_cap": sum(1 for r in rows if at_cap(r)),
        })
    all_anon = [r["anon_max"] for r in report]
    # Program memory at its worst, plus room for the guest kernel, relays
    # and a working file cache; rounded up to 256 MiB.
    need = (max(all_anon) if all_anon else 0) + 512
    suggestion = ((need + 255) // 256) * 256
    if as_json:
        print(json.dumps({"groups": report, "suggested_vm_mib": suggestion}, indent=2))
        return 0
    print(f"{'agents':<20} {'min':>5} {'boxes':>5} {'anon p50':>9} {'p95':>6} {'max':>6} {'cache p50':>10} {'max':>6} {'used max':>9} {'at cap':>7}")
    for g in report:
        print(f"{g['agents']:<20} {g['minutes']:>5} {g['boxes']:>5} {g['anon_p50']:>9} {g['anon_p95']:>6} "
              f"{g['anon_max']:>6} {g['file_p50']:>10} {g['file_max']:>6} {g['usage_max']:>9} {g['at_cap']:>7}")
    print(f"\nsuggested default allowance: {suggestion} MiB (highest program memory + 512 MiB, MiB throughout)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
