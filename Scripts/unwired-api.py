#!/usr/bin/env python3
"""unwired-api: APIs under Sources/ that production code never calls.

Flags every non-private function, method, initializer and computed property
declared under Sources/ whose name has no reference in production Swift code
(Sources/, Packages/*/Sources, Fuzz/, Package.swift, docs/ ... anything not
under a `Tests`/`*Tests` directory). Such an API is either unit-tested but
never wired into the product ("test-only"), or referenced by nothing but
comments and strings ("dead"). Both are reported: the motivating cases
(`LiveSeatbeltChild.releaseAbandoned`, `ActionApprovalCeremonyService
.principalLost`) had lost their test callers too.

    python3 Scripts/unwired-api.py            # check; exit 1 on violations
    python3 Scripts/unwired-api.py --all      # list every raw finding, ignoring the allowlist

Scope
  `public`, `package`, `open`, explicit `internal` and implicit-internal
  declarations (internal is in scope because `@testable import` lets tests
  call it, and the motivating cases were internal). `private`/`fileprivate`
  declarations are out of scope. Members of a `public`/`package`/`private`
  extension inherit that extension's access.

Allowlist: Scripts/unwired-api.allow, one entry per line

    <Type or file stem>.<symbol>  # reason

  Type is the innermost enclosing type or extended type (last dotted
  component); a top-level function uses its file stem. An entry covers every
  overload of that name in that type. Fail closed: an entry without a
  non-empty reason, a malformed or duplicate entry, and a stale entry (the
  symbol is no longer declared there, or production now calls it) all fail
  the check, so the list can only shrink honestly. Prefix the reason with
  `UNWIRED:` when the finding looks like missing wiring or dead code rather
  than intentional test/SDK surface.

Heuristics (name-based, tuned to keep false positives low)
  * Lexing: comments (nested /* */ too) and string literals are blanked
    before identifiers are read, so a name that appears only in a comment or a
    string is not a caller. Multi-line \"\"\" strings, raw #"..."# strings and
    `\\( ... )` interpolation are handled; code inside an interpolation is
    kept and counts as a reference.
  * A reference is any identifier token in production code, except: a
    declaration site (`func x`, `var x`, `let x`, `struct x`, `extension x`,
    ...), and an identifier directly followed by a single `:` with no space
    (argument labels, parameter names, `name: Type` annotations). `a ? b : c`
    keeps the space before `:` in normal style, so `b` still counts.
    `if let x {` / `guard let x else` shorthand counts as a reference to x.
  * Overloads: names are compared, not signatures. If any production token
    names it, every declaration of that name is wired.
  * Initializers: an `init` is wired when its type's name is referenced in
    production outside its own `struct/class/enum/actor/extension` headers
    (`T(...)`, `T.init`, `T.self`, `: T`, ...). Inferred `.init(...)` calls
    are therefore always attributed to the type via its annotation. Reported
    as `T.init`, once per type.
  * Protocol witnesses are skipped: a fixed list of well-known requirement
    names (Codable/Hashable/Equatable/Comparable/CustomStringConvertible/
    Error/Sequence/Collection/AsyncSequence/SwiftUI/ArgumentParser/...), every
    operator function, `override` members, `@objc`/`@_cdecl`/
    `@_silgen_name`/`@IBAction`/`@main`-entry members, and every name declared
    in the body of a `protocol` under Sources whose protocol name is
    referenced in production (a conformance counts as a reference).
    Requirements declared inside protocol bodies are never findings.
  * Names that say they are test seams (`...ForTesting`, `...ForTests`,
    `testing...`) are test-only by construction and skipped.
  * Members of a `private`/`fileprivate` type or extension are out of scope.
  * Only declarations whose enclosing scope is a type, extension or the file
    top level are considered; locals inside function bodies are ignored.
  * A computed property is a `var` whose declaration line reaches `{`
    before any `=` and whose block does not start with willSet/didSet.

Known limitations
  * Name collisions hide findings: an unused `foo()` is wired if any other
    production `foo` exists (another type's method, a local, an enum case).
    The check can only under-report this way, never over-report.
  * A recursive call inside its own body counts as a production reference.
  * An init is judged by the type name only; one unused overload of a used
    type's init is never reported.
  * Members reached only by dynamic means (string-keyed dispatch, @objc
    selectors spelled as strings, dynamicMember lookup, reflection, or
    callers in C/Python/shell) look unwired; allowlist them with that reason.
  * Subscripts and stored properties are not checked.
  * Unbalanced braces across `#if` branches, and regex literals containing
    quotes, can confuse scope tracking for the rest of that file.
  * Attributes are read from the declaration line and from `@...` lines
    directly above it only.
"""
from __future__ import annotations

import bisect
import re
import sys
import time
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources"
ALLOW = ROOT / "Scripts" / "unwired-api.allow"

# Requirement names of protocols outside this repo (stdlib, Foundation,
# SwiftUI, ArgumentParser, swift-nio, ...), plus entry points.
WITNESS_NAMES = frozenset("""
description debugDescription customMirror playgroundDescription
encode hash hashValue errorDescription failureReason recoverySuggestion
helpAnchor localizedDescription errorUserInfo errorCode errorDomain
run validate main callAsFunction makeIterator next makeAsyncIterator
startIndex endIndex index formIndex distance count isEmpty underestimatedCount
rawValue allCases id body makeBody makeCoordinator makeNSView updateNSView
makeUIView updateUIView dismantleNSView sizeThatFits reduce defaultValue
unwrap wrappedValue projectedValue buildBlock buildExpression buildOptional
buildEither buildArray buildFinalResult buildLimitedAvailability
buildPartialBlock dynamicallyCall
channelRead channelActive channelInactive channelReadComplete errorCaught
handlerAdded handlerRemoved userInboundEventTriggered write flush
decode decodeLast encodeIfPresent
helpMessage completion
perform openAppWhenRun displayRepresentation typeDisplayRepresentation
appShortcuts includedPackages userNotificationCenter placeSubviews
isProcessTrusted showCursor hideCursor send scrolled setTerminalTitle
sizeChanged hostCurrentDirectoryUpdate requestOpenLink bell
""".split())

# Names that say they are test seams: test-only by construction.
TEST_SEAM_RE = re.compile(r"(ForTesting|ForTests)$|^testing[A-Z_]")
ACCESS_PUBLIC = {"public", "package", "open"}
ACCESS_HIDDEN = {"private", "fileprivate"}
ACCESS_ALL = ACCESS_PUBLIC | ACCESS_HIDDEN | {"internal"}
SKIP_ATTRS = {"override", "@objc", "@_cdecl", "@_silgen_name", "@IBAction",
              "@IBOutlet", "@NSManaged", "@_dynamicReplacement", "@main"}
MODIFIER_WORDS = {"func", "var", "let", "subscript", "init", "override",
                  "final", "static", "class", "public", "private", "fileprivate",
                  "internal", "package", "open", "required", "convenience",
                  "nonisolated", "dynamic", "mutating", "lazy", "weak", "unowned"}


# ─── Lexing ──────────────────────────────────────────────────────────────────

CODE_RE = re.compile(r'//|/\*|(#*)("""|")')
CODE_INTERP_RE = re.compile(r'//|/\*|(#*)("""|")|[()]')
BLOCK_RE = re.compile(r'/\*|\*/')
_string_re_cache: dict[tuple[int, bool], re.Pattern[str]] = {}


def _string_re(hashes: int, multiline: bool) -> re.Pattern[str]:
    key = (hashes, multiline)
    pat = _string_re_cache.get(key)
    if pat is None:
        esc = re.escape("\\" + "#" * hashes)
        close = re.escape(('"""' if multiline else '"') + "#" * hashes)
        alts = [esc + r"(\(|.)", close]
        if not multiline:
            alts.append(r"\n")  # unterminated single-line string: recover
        pat = re.compile("|".join(alts), re.S)
        _string_re_cache[key] = pat
    return pat


def strip_swift(src: str) -> str:
    """Blank comments and string literals (keeping newlines and length);
    code inside string interpolation is kept."""
    n = len(src)
    blanks: list[tuple[int, int]] = []

    def scan_string(i: int, hashes: int, multiline: bool) -> int:
        pat = _string_re(hashes, multiline)
        start = i
        while True:
            m = pat.search(src, i)
            if m is None:
                blanks.append((start, n))
                return n
            if m.group(1) == "(":
                blanks.append((start, m.end()))
                i = scan_code(m.end(), True)
                start = i - 1  # blank the closing paren
                continue
            if m.group(1) is not None:
                i = m.end()
                continue
            blanks.append((start, m.end()))
            return m.end()

    def scan_code(i: int, interp: bool) -> int:
        depth = 0
        pat = CODE_INTERP_RE if interp else CODE_RE
        while True:
            m = pat.search(src, i)
            if m is None:
                return n
            tok = m.group(0)
            if tok == "//":
                j = src.find("\n", m.start())
                j = n if j < 0 else j
                blanks.append((m.start(), j))
                i = j
            elif tok == "/*":
                d, k = 1, m.end()
                while d and k < n:
                    b = BLOCK_RE.search(src, k)
                    if b is None:
                        k = n
                        break
                    d += 1 if b.group(0) == "/*" else -1
                    k = b.end()
                blanks.append((m.start(), k))
                i = k
            elif tok == "(":
                depth += 1
                i = m.end()
            elif tok == ")":
                if depth == 0:
                    return m.end()
                depth -= 1
                i = m.end()
            else:
                hashes = len(m.group(1))
                i = scan_string(m.end(), hashes, m.group(2) == '"""')

    scan_code(0, False)
    if not blanks:
        return src
    out: list[str] = []
    pos = 0
    for s, e in sorted(blanks):
        if e <= pos:
            continue
        s = max(s, pos)
        out.append(src[pos:s])
        seg = src[s:e]
        out.append(re.sub(r"[^\n]", " ", seg))
        pos = e
    out.append(src[pos:])
    return "".join(out)


# ─── References ──────────────────────────────────────────────────────────────

# Identifier not used as a label / parameter name / annotation (`name:`).
REF_RE = re.compile(r"\b([A-Za-z_]\w*)\b(?!:(?!:))")
# Declaration sites: subtract them from the reference counts.
DECL_SITE_RE = re.compile(
    r"\b(?:func|var|let|struct|class|enum|actor|protocol|extension|typealias|associatedtype)\s+"
    r"(?:(?:func|var|let)\s+)?`?([A-Za-z_]\w*)`?\b(?![.:])(?!\s*(?:[{,.]|else\b))")


def ref_counts(text: str) -> Counter[str]:
    c = Counter(REF_RE.findall(text))
    c.subtract(DECL_SITE_RE.findall(text))
    return c


# ─── Declarations ────────────────────────────────────────────────────────────

WALK_RE = re.compile(
    r"[{}]|\b(struct|class|actor|enum|protocol|extension|func|init|var|subscript|deinit|let|typealias|case)\b")
NAME_AFTER_RE = re.compile(r"\s+`?([A-Za-z_]\w*)`?")
EXT_NAME_RE = re.compile(r"\s+([A-Za-z_][\w.]*)")
COMPUTED_RE = re.compile(r"[^=\n{;]*\{\s*(\w*)")
WORD_RE = re.compile(r"@?\w+")
TYPE_KINDS = {"struct", "class", "actor", "enum", "protocol", "extension"}


class Decl:
    __slots__ = ("path", "line", "owner", "name", "kind")

    def __init__(self, path: str, line: int, owner: str, name: str, kind: str):
        self.path, self.line, self.owner, self.name, self.kind = path, line, owner, name, kind

    @property
    def key(self) -> str:
        return f"{self.owner}.{self.name}"


def modifiers(text: str, at: int) -> set[str]:
    ls = text.rfind("\n", 0, at) + 1
    seg = text[ls:at]
    cut = max(seg.rfind("{"), seg.rfind("}"), seg.rfind(";"))
    words = set(WORD_RE.findall(seg[cut + 1:]))
    # attribute-only lines directly above
    end = ls - 1
    while end > 0:
        ps = text.rfind("\n", 0, end) + 1
        line = text[ps:end].strip()
        if not line.startswith("@"):
            break
        words.update(WORD_RE.findall(line))
        end = ps - 1
    return words


def parse_decls(rel: str, stem: str, text: str, protos: dict[str, set[str]]) -> list[Decl]:
    decls: list[Decl] = []
    # stack entries: (kind, name, access-inherited-by-members or None)
    stack: list[tuple[str, str | None, str | None]] = []
    pending: tuple[str, str | None, str | None] | None = None
    line_of = _line_index(text)
    for m in WALK_RE.finditer(text):
        tok = m.group(0)
        if tok == "{":
            stack.append(pending or ("block", None, None))
            pending = None
            continue
        if tok == "}":
            if stack:
                stack.pop()
            pending = None
            continue
        end = m.end()
        if tok in ("let", "typealias", "case", "subscript", "deinit"):
            pending = ("member", None, None)
            continue
        if tok in TYPE_KINDS:
            if tok == "class":
                nm = NAME_AFTER_RE.match(text, end)
                prev = text[:m.start()].rstrip()[-1:]
                if nm is None or nm.group(1) in MODIFIER_WORDS or prev in (":", ","):
                    continue
            mods = modifiers(text, m.start())
            if tok == "extension":
                nm = EXT_NAME_RE.match(text, end)
                name = nm.group(1).split(".")[-1] if nm else None
                access = next((a for a in ("public", "package", "open", "private", "fileprivate", "internal")
                               if a in mods), None)
                pending = ("extension", name, access)
            else:
                nm = NAME_AFTER_RE.match(text, end)
                hidden = "private" if mods & ACCESS_HIDDEN else None
                pending = ("protocol" if tok == "protocol" else "type", nm.group(1) if nm else None, hidden)
            if any(s[2] in ACCESS_HIDDEN for s in stack):
                pending = (pending[0], pending[1], "private")
            continue
        # func / init / var
        if tok == "init":
            prev = text[:m.start()].rstrip()[-1:]
            if prev == ".":
                continue
            name: str | None = "init"
        else:
            nm = NAME_AFTER_RE.match(text, end)
            name = nm.group(1) if nm else None  # None: operator
        pending = ("member", None, None)
        top = stack[-1] if stack else None
        if top is not None and top[0] not in ("type", "extension", "protocol"):
            continue
        if name is None:
            continue
        if top is not None and top[0] == "protocol":
            if top[1]:
                protos.setdefault(top[1], set()).add(name)
            continue
        if tok == "var":
            c = COMPUTED_RE.match(text, nm.end()) if nm else None
            if c is None or c.group(1) in ("willSet", "didSet"):
                continue
        mods = modifiers(text, m.start())
        if mods & SKIP_ATTRS:
            continue
        explicit = mods & ACCESS_ALL
        if explicit & ACCESS_PUBLIC:
            pass
        elif explicit & ACCESS_HIDDEN:
            continue
        elif top is not None and top[2] in ACCESS_HIDDEN:
            continue  # member of a private/fileprivate type or extension
        owner = (top[1] if top and top[1] else stem)
        decls.append(Decl(rel, line_of(m.start()), owner, name, tok))
    return decls


def _line_index(text: str):
    starts = [m.start() for m in re.finditer("\n", text)]

    def line_of(off: int) -> int:
        return bisect.bisect_left(starts, off) + 1
    return line_of


# ─── Driver ──────────────────────────────────────────────────────────────────

def is_test_path(p: Path) -> bool:
    return any(part == "Tests" or part.endswith("Tests") for part in p.relative_to(ROOT).parts[:-1])


def swift_files():
    for p in sorted(ROOT.rglob("*.swift")):
        rel = p.relative_to(ROOT).parts
        if any(part.startswith(".") for part in rel):
            continue
        yield p


def parse_allow() -> tuple[dict[str, tuple[int, str]], list[str]]:
    entries: dict[str, tuple[int, str]] = {}
    errors: list[str] = []
    if not ALLOW.exists():
        return entries, errors
    key_re = re.compile(r"^[A-Za-z_]\w*\.[A-Za-z_]\w*$")
    for n, raw in enumerate(ALLOW.read_text().splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        key, sep, reason = line.partition("#")
        key, reason = key.strip(), reason.strip()
        where = f"Scripts/unwired-api.allow:{n}"
        if not sep or not reason:
            errors.append(f"{where} {key or line}: entry has no reason (`<Type>.<symbol>  # reason`)")
            continue
        if not key_re.match(key):
            errors.append(f"{where} {key}: malformed entry, expected `<Type or file stem>.<symbol>`")
            continue
        if key in entries:
            errors.append(f"{where} {key}: duplicate entry")
            continue
        entries[key] = (n, reason)
    return entries, errors


def main(argv: list[str]) -> int:
    show_all = "--all" in argv
    t0 = time.monotonic()
    prod: Counter[str] = Counter()
    test: Counter[str] = Counter()
    decls: list[Decl] = []
    protos: dict[str, set[str]] = {}
    for p in swift_files():
        text = strip_swift(p.read_text(encoding="utf-8", errors="replace"))
        counts = ref_counts(text)
        (test if is_test_path(p) else prod).update(counts)
        if p.is_relative_to(SOURCES):
            decls.extend(parse_decls(p.relative_to(ROOT).as_posix(), p.stem, text, protos))

    witness = set(WITNESS_NAMES)
    for proto, names in protos.items():
        if prod[proto] > 0:
            witness |= names

    findings: dict[str, list[tuple[Decl, str]]] = {}
    for d in decls:
        if d.kind == "init":
            ref = d.owner
        else:
            if d.name in witness or TEST_SEAM_RE.search(d.name):
                continue
            ref = d.name
        if prod[ref] > 0:
            continue
        status = "test-only" if test[ref] > 0 else "dead"
        findings.setdefault(d.key, []).append((d, status))
    # one finding per type for inits
    for k, v in findings.items():
        if k.endswith(".init"):
            v[:] = v[:1]

    allow, errors = parse_allow()
    violations: list[str] = []
    for key in sorted(findings, key=lambda k: (findings[k][0][0].path, findings[k][0][0].line)):
        if show_all or key not in allow:
            for d, status in findings[key]:
                violations.append(f"{d.path}:{d.line} {key} ({status})")
    if not show_all:
        declared = {d.key for d in decls}
        for key, (n, _) in sorted(allow.items(), key=lambda kv: kv[1][0]):
            if key not in findings:
                why = ("no longer a finding: production references it now" if key in declared
                       else "no longer declared, or now private")
                errors.append(f"Scripts/unwired-api.allow:{n} {key}: stale entry ({why}); remove it")

    elapsed = time.monotonic() - t0
    if violations or errors:
        print(f"✗ unwired-api ({len(violations)} unwired, {len(errors)} allowlist errors, {elapsed:.1f}s)")
        for e in errors:
            print(e)
        for v in violations:
            print(v)
        if violations:
            print("hint: wire it into a production caller, delete it, or add "
                  "`<Type>.<symbol>  # reason` to Scripts/unwired-api.allow "
                  "(prefix the reason with UNWIRED: if it is missing wiring)")
        return 1
    print(f"✓ unwired-api ({len(allow)} allowlisted, {elapsed:.1f}s)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
