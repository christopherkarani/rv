#!/usr/bin/env python3
"""isolation-areas: the RVIsolation module map, checked and used.

The Areas table in Sources/RVIsolation/README.md is the only list. In its
Files column a backticked name is a file without `.swift` (C files keep `.c`)
or a glob such as `Secret*`. An exact name beats a glob; a longer glob beats a
shorter one. Other backticked names there must be real identifiers.

    python3 Scripts/isolation-areas.py check       # preflight: every file in exactly one area
    python3 Scripts/isolation-areas.py list        # each area's id and files
    python3 Scripts/isolation-areas.py tests ID    # `swift test --filter` regex for one area
    python3 Scripts/isolation-areas.py --self-test

`tests` picks the RVIsolationTests files that name something the area
declares. It is a fast loop while editing, not proof: a test that reaches the
area only through another area's types is not picked. Scripts/gate.sh with no
arguments picks the full set.
"""
from __future__ import annotations

import fnmatch
import re
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MAP = "Sources/RVIsolation/README.md"
TEST_TARGET = "RVIsolationTests"

COMMENT = re.compile(r"//[^\n]*")
NAME = re.compile(r"\w+(?:[.+]\w+)*")
GLOB = re.compile(r"\w*(?:\*\w*)+")
TOP_LEVEL = r"^(?!private|fileprivate)(?:[^\s/#}}].*?\s)??(?:{})\s+(\w+)"
NAMED = re.compile(TOP_LEVEL.format("struct|class|enum|actor|protocol|typealias|let|var"), re.M)
FUNCTION = re.compile(TOP_LEVEL.format("func"), re.M)
CALL = re.compile(r"(?<![.\w])(?<!func )(\w+)\s*\(")
EXTENSION = re.compile(r"^(?!private|fileprivate)[^\n/]*?\bextension\s+(\w+)(.*?)^\}", re.M | re.S)
MEMBER = re.compile(r"^    (?! )(?!private|fileprivate)[^\n]*?\b(?:func|var|let)\s+(\w+)", re.M)
SUITE = re.compile(r"\b(?:struct|class|enum|actor|extension)\s+(\w+)")
FREE_TEST = re.compile(r"^@Test\b.*?\bfunc\s+(\w+)", re.M | re.S)


def words(text: str) -> set[str]:
    return set(re.findall(r"\w+", text))


def code(path: Path) -> str:
    return COMMENT.sub("", path.read_text(encoding="utf-8", errors="replace"))


def area_id(title: str) -> str:
    """`Box micro-VM (M1)` is `box-micro-vm`."""
    return re.sub(r"[^a-z0-9]+", "-", re.sub(r"\(.*?\)", "", title).lower()).strip("-")


def read_areas(root: Path) -> dict[str, list[str]]:
    """Area id to the backticked names in its Files column."""
    section = (root / MAP).read_text(encoding="utf-8").partition("\n## Areas\n")[2].partition("\n## ")[0]
    areas: dict[str, list[str]] = {}
    for line in section.splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if not line.lstrip().startswith("|") or cells[0] == "Area" or not "".join(cells).strip("-: "):
            continue
        if len(cells) != 3 or not area_id(cells[0]) or area_id(cells[0]) in areas:
            raise ValueError(f"{MAP}: bad or repeated area row: {line[:60]}")
        areas[area_id(cells[0])] = re.findall(r"`([^`]+)`", cells[1])
    if not areas:
        raise ValueError(f"{MAP}: no table under `## Areas`")
    return areas


def source_files(root: Path) -> dict[str, Path]:
    """Name in the map to path. Covers modules split out of RVIsolation too."""
    files: dict[str, Path] = {}
    for path in sorted((root / "Sources").glob("RVIsolation*/**/*")):
        if path.suffix not in (".swift", ".c"):
            continue
        name = path.stem if path.suffix == ".swift" else path.name
        if name in files:
            raise ValueError(f"{path.relative_to(root)}: same name as {files[name].relative_to(root)}; the map cannot tell them apart")
        files[name] = path
    return files


def owners(name: str, areas: dict[str, list[str]]) -> list[str]:
    """Areas that claim a file most specifically. One owner is a good map."""
    best, claims = 0, []
    for area, names in areas.items():
        globs = [len(n) for n in names if GLOB.fullmatch(n) and fnmatch.fnmatchcase(name, n)]
        rank = 1000 if name in names else max(globs, default=0)
        if rank > best:
            best, claims = rank, [area]
        elif rank and rank == best:
            claims.append(area)
    return claims


def check(root: Path) -> list[str]:
    areas, files = read_areas(root), source_files(root)
    errors = []
    for name, path in files.items():
        claims = owners(name, areas)
        where = path.relative_to(root).as_posix()
        if not claims:
            errors.append(f"{where}: in no area; add `{name}` to the Files column of one row in {MAP}")
        elif len(claims) > 1:
            errors.append(f"{where}: in {len(claims)} areas ({', '.join(claims)}); keep one")
    known = set().union(*(words(code(p)) for p in files.values())) if files else set()
    for area, names in areas.items():
        for n in names:
            if GLOB.fullmatch(n):
                stale = not any(fnmatch.fnmatchcase(f, n) for f in files)
            else:
                stale = bool(NAME.fullmatch(n)) and n not in files and not set(re.split(r"[.+]", n)) <= known
            if stale:
                errors.append(f"{MAP}: `{n}` ({area}) names no file or symbol in RVIsolation; remove or rename it")
    return errors


def test_filter(root: Path, area: str) -> str:
    areas = read_areas(root)
    if area not in areas:
        raise ValueError(f"unknown area {area!r}; one of: {', '.join(areas)}")
    declared: set[str] = set()
    functions: set[str] = set()
    module: set[str] = set()
    extensions: list[tuple[str, set[str]]] = []  # (extended type, member names)
    for name, path in source_files(root).items():
        if path.suffix != ".swift":
            continue
        text = code(path)
        names = set(NAMED.findall(text))
        module |= names
        if owners(name, areas) == [area]:
            declared |= names | {name}
            functions |= set(FUNCTION.findall(text))
            extensions += [(t, set(MEMBER.findall(body))) for t, body in EXTENSION.findall(text)]
    picked: set[str] = set()
    for path in sorted((root / "Tests" / TEST_TARGET).rglob("*.swift")):
        text = code(path)
        if "@Test" not in text:
            continue
        used = words(text)
        # A free function counts when called: `kind` is also a common local.
        # An extension of another area's type counts when both names appear.
        # Not `String` and the like: `url` or `open` would match everything.
        extended = any(t in module and t in used and used & names for t, names in extensions)
        if not (used & declared or functions & set(CALL.findall(text)) or extended):
            continue
        for line in text.splitlines():
            if line[:1].strip() and not line.startswith("#"):
                picked |= set(SUITE.findall(line))
        picked |= set(FREE_TEST.findall(text))
    if not picked:
        raise ValueError(f"no {TEST_TARGET} file names anything in area {area!r}")
    return rf"{TEST_TARGET}\.({'|'.join(sorted(picked))})(/|\(|$)"


def self_test() -> int:
    failures = 0

    def expect(what: str, got, want) -> None:
        nonlocal failures
        if got != want:
            print(f"isolation-areas self-test: {what}: got {got!r}, want {want!r}", file=sys.stderr)
            failures += 1

    def tree(files: dict[str, str], rows: str) -> Path:
        root = Path(tempfile.mkdtemp(dir=scratch))
        table = f"# M\n\n## Areas\n\n| Area | Files | What it owns |\n|---|---|---|\n{rows}\n\n## Next\n\n| `Not` | `a` | row |\n"
        for name, text in {MAP: table, **files}.items():
            (root / name).parent.mkdir(parents=True, exist_ok=True)
            (root / name).write_text(text)
        return root

    def raises(action) -> bool:
        try:
            action()
        except ValueError:
            return True
        return False

    src = "Sources/RVIsolation/"
    with tempfile.TemporaryDirectory() as scratch:
        expect("id", area_id("Box agent launch (6.1, 6.2)"), "box-agent-launch")
        files = {
            src + "Door.swift": "public struct Door {}\nprivate func hidden() {}\nenum Latch {}\nfunc kind() {}\nlet hingeCount = 2\n",
            src + "SecretKey.swift": "enum SecretKey {}\n",
            src + "SecretRunPlan.swift": "extension Door {\n    func lockPlan() {}\n}\nextension String {\n    var url: Int { 0 }\n}\n"
                                         "struct Plan {\n    var size = 0\n}\n",
            src + "wall.c": "int wall;\n",
            "Sources/RVIsolationCore/Pipe.swift": "enum Pipe {}\n",
        }
        rows = ("| Doors (D1) | `Door` (holds `Pipe`), `wall.c`, `.git/config` | x |\n"
                "| Secrets | `Secret*` | x |\n| Secret run | `SecretRun*` | x |")
        good = tree(files, rows)
        expect("complete map", check(good), [])
        expect("longer glob wins", owners("SecretRunPlan", read_areas(good)), ["secret-run"])
        expect("exact name wins", owners("SecretKey", {"a": ["SecretKey"], "b": ["Secret*"]}), ["a"])

        unlisted = check(tree({**files, src + "Box.swift": ""}, rows))
        expect("unlisted file", [e.split(";")[0] for e in unlisted], [src + "Box.swift: in no area"])
        twice = check(tree(files, rows + "\n| More | `Door` | x |"))
        expect("file in two areas", len(twice) == 1 and "in 2 areas (doors, more)" in twice[0], True)
        stale = check(tree(files, rows + "\n| More | `Gone`, `Old*` | x |"))
        expect("stale names", [("`Gone`" in e, "`Old*`" in e) for e in stale], [(True, False), (False, True)])
        dotted = check(tree(files, rows + "\n| More | `Gone.swift`, `Door.gone` | x |"))
        expect("stale dotted names", len(dotted), 2)
        expect("row without spaces", len(check(tree(files, rows + "\n|More|`Gone`|x|"))), 1)
        expect("two files, one name", raises(lambda: check(tree({**files, "Sources/RVIsolationCore/Door.swift": ""}, rows))), True)
        expect("repeated area", raises(lambda: check(tree(files, rows + "\n| Secrets | `Q` | x |"))), True)
        expect("no table", raises(lambda: check(tree(files, ""))), True)

        tests = f"Tests/{TEST_TARGET}/"
        tested = tree({
            **files,
            tests + "A.swift": '@Suite("one struct here", .serialized) struct DoorTests {\n    @Test func a() { _ = Door() }\n}\n',
            tests + "B.swift": "@Test(.enabled(if: x))\nfunc keyIsShort() { _ = SecretKey.self }\n",
            tests + "C.swift": "// Door\nstruct Unrelated {\n    @Test func a() {}\n}\n",
            tests + "D.swift": "extension PlanTests {\n    @Test func p() { make().lockPlan() as Door }\n}\n",
            tests + "E.swift": "struct NoiseTests {\n    @Test func n() { let url: String; _ = Door().size }\n}\n",
            tests + "F.swift": "struct LatchTests {\n    @Test func l() { _ = Latch.self }\n}\n",
            tests + "G.swift": "struct CallTests {\n    @Test func c() { kind() }\n}\n",
            tests + "H.swift": "struct KindTests {\n    @Test func k() { let kind = 1; _ = x.kind() }\n}\n",
            tests + "I.swift": "struct HingeTests {\n    @Test func h() { _ = hingeCount }\n}\n",
            tests + "Helper.swift": "struct DoorHelper { let d: Door }\n",
        }, rows)

        def picks(area: str, test: str) -> bool:
            return re.search(test_filter(tested, area), f"{TEST_TARGET}.{test}") is not None

        expect("suite", picks("doors", "DoorTests/a()"), True)
        expect("type with no modifier", picks("doors", "LatchTests/l()"), True)
        expect("free function call", picks("doors", "CallTests/c()"), True)
        expect("same word, not a call", picks("doors", "KindTests/k()"), False)
        expect("global value", picks("doors", "HingeTests/h()"), True)
        expect("comment is not a use", picks("doors", "Unrelated/a()"), False)
        expect("whole name only", picks("doors", "DoorTestsMore/a()"), False)
        expect("helper file", "DoorHelper" in test_filter(tested, "doors"), False)
        expect("free test", picks("secrets", "keyIsShort()"), True)
        expect("extension member", picks("secret-run", "PlanTests/p()"), True)
        expect("only the extension's own members, only our types", picks("secret-run", "NoiseTests/n()"), False)
        expect("other area", picks("secret-run", "DoorTests/a()"), False)
        expect("unknown area", raises(lambda: test_filter(tested, "nope")), True)
        expect("area with no tests", raises(lambda: test_filter(good, "doors")), True)
    print("isolation-areas self-test: " + (f"{failures} failed" if failures else "ok"))
    return 1 if failures else 0


def main(argv: list[str]) -> int:
    if argv == ["--self-test"]:
        return self_test()
    try:
        if argv == ["check"]:
            errors = check(ROOT)
            print(f"isolation-areas: {len(errors)} violation(s)")
            print("\n".join(errors), end="\n" if errors else "")
            return 1 if errors else 0
        if argv == ["list"]:
            areas = read_areas(ROOT)
            for area in areas:
                print(area + ": " + " ".join(n for n in source_files(ROOT) if owners(n, areas) == [area]))
            return 0
        if len(argv) == 2 and argv[0] == "tests":
            print(test_filter(ROOT, argv[1]))
            return 0
    except (OSError, ValueError) as error:
        # Two lines: preflight drops the first one as a header.
        print(f"isolation-areas: failed\n{error}", file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
