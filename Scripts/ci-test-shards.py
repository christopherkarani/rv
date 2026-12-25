#!/usr/bin/env python3
"""Scripts/ci-test-shards.py check | --self-test

The Linux test shards are named twice: Package.swift (`testShards`) says
which test targets each one keeps, pr.yml's matrix says which ones run. A
shard missing from the matrix would drop its tests from every pull request
without a red check, so preflight compares the two. It also fails on a
target that is not in Tests/: a renamed one would quietly move to `rest`.
"""
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def problems(manifest: str, workflow: str, test_dirs: set[str]) -> list[str]:
    block = re.search(r"^let testShards: \[String: Set<String>\] = \[\n(.*?)^\]", manifest, re.DOTALL | re.MULTILINE)
    # Every list of shard names in the workflow: '["service","cli",...]'.
    matrix = re.search(r"github\.event_name == 'pull_request' && '(\[[^']*\])' \|\| '\[\"all\"\]'", workflow)
    if not block or not matrix:
        return ["cannot find testShards in Package.swift or the shard matrix in pr.yml"]
    shards = {name: re.findall(r'"(\w+)"', targets)
              for name, targets in re.findall(r'^\s*"([\w-]+)": \[(.*?)\]', block[1], re.DOTALL | re.MULTILINE)}
    found = []
    wanted, run = sorted([*shards, "rest"]), sorted(json.loads(matrix[1]))
    if wanted != run:
        found.append(f"Package.swift has shards {wanted}, pr.yml runs {run}")
    seen: dict[str, str] = {}
    for shard, targets in shards.items():
        for target in targets:
            if target not in test_dirs:
                found.append(f"shard {shard} names {target}, which is not in Tests/")
            if target in seen:
                found.append(f"{target} is in shards {seen[target]} and {shard}")
            seen[target] = shard
    return found


def self_test() -> int:
    def manifest(body: str) -> str:
        return f"let testShards: [String: Set<String>] = [\n{body}]\n"

    def workflow(names: list[str]) -> str:
        return f"github.event_name == 'pull_request' && '{json.dumps(names)}' || '[\"all\"]'"

    good = manifest('    "a": ["XTests"],\n    "b": ["YTests", "ZTests"],\n')
    dirs = {"XTests", "YTests", "ZTests"}
    cases = [
        (good, workflow(["a", "b", "rest"]), dirs, 0),
        (good, workflow(["a", "rest"]), dirs, 1),
        (good, workflow(["a", "b"]), dirs, 1),
        (good, workflow(["a", "b", "rest"]), {"XTests", "YTests"}, 1),
        (manifest('    "a": ["XTests"],\n    "b": ["XTests"],\n'), workflow(["a", "b", "rest"]), dirs, 1),
        ("", workflow(["rest"]), dirs, 1),
        (good, "", dirs, 1),
    ]
    bad = [i for i, (m, w, d, n) in enumerate(cases) if len(problems(m, w, d)) != n]
    print(f"ci-test-shards: self-test {'failed: cases ' + str(bad) if bad else 'ok'}")
    return 1 if bad else 0


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    if sys.argv[1:] != ["check"]:
        print(__doc__.splitlines()[0], file=sys.stderr)
        return 2
    found = problems((ROOT / "Package.swift").read_text(), (ROOT / ".github/workflows/pr.yml").read_text(),
                     {p.name for p in (ROOT / "Tests").iterdir() if p.is_dir()})
    for line in found:
        print(f"ci-test-shards: {line}", file=sys.stderr)
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
