/// What an agent did in the box, for rv term (``BoxTurnVerb/steps``):
/// every agent keeps its own session log in the guest home (Claude Code,
/// Codex, Pi), and a fixed, read-only script turns new lines of one log
/// into short rows. No hook in the agent and no image change: the script
/// travels as `python3 -I -c` text, like ``BoxTurnVerb/runsScript``.
///
/// The script's source of record is
/// `Packages/rv-microvm/image/guest-init/rv-box-steps.py`; a test keeps
/// ``script`` the same text. What a row may hold is written at its top: no
/// command output and no file contents leave the box.
///
/// This file is compiled into two modules: `RVMicroVMCore/BoxStepsWire.swift`
/// in `Packages/rv-microvm` is a symlink to it. Keep it pure: no imports,
/// no I/O.
package enum BoxStepsWire {
    /// The interpreter the agent image ships (Containerfile: python3).
    package static let interpreter = "/usr/bin/python3"

    /// Guest argv before the words: isolated mode, the script as text.
    package static var guestArguments: [String] { [interpreter, "-I", "-c", script] }

    /// The guest's script (`rv-box-steps.py`), byte for byte.
    package static let script = #"""
#!/usr/bin/python3 -I
# rv-box-steps: what an agent did in the box, as short rows, for rv term on
# the Mac. Read only. Runs in the guest as the guest user, from the holder,
# with this exact text (BoxStepsWire.script in Sources/RVIsolation is the
# copy rv sends; BoxStepsWireTests keeps the two the same).
#
# Every agent keeps its own session log in the guest home: Claude Code
# (~/.claude/projects/<dir>/<id>.jsonl), Codex
# (~/.codex/sessions/<y>/<m>/<d>/rollout-*.jsonl) and Pi
# (~/.pi/agent/sessions/<dir>/<id>.jsonl); joining agents' homes sit under
# ~/.rv-seats/<seat>/. This reads them; it writes nothing.
#
#   (no words)        file <TAB> <bytes> <TAB> <mtime> <TAB> <home-relative path>
#                     newest first, at most 40, changed in the last 8 days.
#   <path> <offset>   chunk <TAB> <next offset> <TAB> <bytes>
#                     then row <TAB> <json> per step, from the log's complete
#                     lines after <offset>, at most 1 MiB of them per call.
#                     An offset past the end (the log was replaced) starts over.
#                     Exit 3 when there is no such log.
#
# A row keeps only: t (unix seconds), k (prompt run read edit write search
# tool said done end), s (subject: a command, a path, a first line, at most
# 240 characters, secret-shaped words masked), id (pairs a call with its
# done row), ok, x (exit code), ms, a and r (lines added and removed). No
# command output and no file contents leave the box.
#
# A "use" row is one model call's usage, for rv usage: m (model), i, o, cr,
# cw (input, output, cache read and cache write tokens), c (the cost in
# millionths of a dollar, when the agent wrote one) and id (the call: the
# last row of an id counts, once). Numbers and a model name only. One with
# no numbers names the model of the Codex rows after it.
import difflib, json, os, pwd, re, sys, time


def home():
    # The guest user's home from its passwd entry: the holder's exec does
    # not set HOME. RV_STEPS_HOME is for tests on the Mac and in CI.
    if os.environ.get("RV_STEPS_HOME"):
        return os.environ["RV_STEPS_HOME"]
    try:
        return pwd.getpwuid(os.getuid()).pw_dir or "/home/rv"
    except KeyError:
        return "/home/rv"


HOME = home()
MAX_READ = 1 << 20
SUBJECT = 240
PATTERNS = (
    re.compile(r"^(\.rv-seats/[a-z0-9_-]+/)?\.claude/projects/[A-Za-z0-9._=+-]+/[A-Za-z0-9._-]+\.jsonl$"),
    re.compile(r"^(\.rv-seats/[a-z0-9_-]+/)?\.codex/sessions/[0-9]{4}/[0-9]{2}/[0-9]{2}/rollout-[A-Za-z0-9._:-]+\.jsonl$"),
    re.compile(r"^(\.rv-seats/[a-z0-9_-]+/)?\.pi/agent/sessions/[A-Za-z0-9._=+-]+/[A-Za-z0-9._-]+\.jsonl$"),
)
SECRET = re.compile(
    r"(sk-[A-Za-z0-9_-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[abpr]-[A-Za-z0-9-]{10,}"
    r"|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{30,}|eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"
    # A secret's name (its closing quote too, as in JSON), a flag, an
    # Authorization header or `-u name:`, kept; then the whole value, to its
    # closing quote.
    r"|(?P<name>(?i:(?:key|token|secret|password|passwd)[A-Za-z0-9_]*(?:\\*['\"])?\s*[=:]"
    r"|--?(?:(?:[a-z0-9]+-)*(?:token|secret|password|passwd|apikey)|(?:[a-z0-9]+-)+key) (?!-)"
    r"|authorization(?:\\*['\"])?\s*[=:]\s*(?:\\*['\"])?(?:(?:bearer|basic|token) )?"
    r"|(?<!\S)(?:-u|--user)[ =]?['\"]?[^\s:'\"]+:))"
    r"\s*(?:\$?\"(?:\\.|[^\"\\]){8,}|\$?'(?:\\.|[^'\\]){8,}|\\+\"[^\"]{8,}|\\+'[^']{8,}|[^\s'\"]{8,}))"
)
URL_PASSWORD = re.compile(r"(://[^\s/?#:@'\"]*:)[^\s/?#'\"]+(?=@)")


def mask(text):
    return URL_PASSWORD.sub(r"\1•••", SECRET.sub(lambda m: (m.group("name") or "") + "•••", text))


def subject(text):
    if not isinstance(text, str):
        return ""
    one = " ".join(text.split())
    # A whole file can be in one command, and only its start is shown: the
    # patterns above take the square of the length on some text.
    if len(one) > 2000:
        one = one[:2000].rsplit(" ", 1)[0] + "…"
    one = mask(one)
    return one if len(one) <= SUBJECT else one[: SUBJECT - 1] + "…"


def first_line(text):
    if not isinstance(text, str):
        return ""
    for line in text.splitlines():
        if line.strip():
            return subject(line)
    return ""


def stamp(value):
    if isinstance(value, (int, float)):
        return value / 1000.0 if value > 1e11 else float(value)
    if isinstance(value, str) and value:
        try:
            from datetime import datetime
            return datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
        except ValueError:
            return None
    return None


def counts(old, new):
    a = r = 0
    for op in difflib.SequenceMatcher(None, (old or "").splitlines(), (new or "").splitlines(), autojunk=False).get_opcodes():
        tag, i1, i2, j1, j2 = op
        if tag in ("replace", "delete"):
            r += i2 - i1
        if tag in ("replace", "insert"):
            a += j2 - j1
    return a, r


def patch_counts(text):
    a = r = 0
    for line in (text or "").splitlines():
        if line.startswith("+") and not line.startswith("+++"):
            a += 1
        elif line.startswith("-") and not line.startswith("---"):
            r += 1
    return a, r


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for block in content:
            if isinstance(block, dict) and block.get("type") in ("text", "input_text", "output_text"):
                parts.append(block.get("text") or "")
        return "\n".join(parts)
    return ""


def is_noise_prompt(text):
    t = (text or "").lstrip()
    return not t or t.startswith(("<", "Caveat:", "[Request interrupted")) or "<command-name>" in t


EXIT = re.compile(r"(?:Exit code|exit code|exited with code|Process exited with code)[:\s]+(-?\d+)")
WALL = re.compile(r"Wall time:\s*([0-9.]+)\s*seconds")


def exit_of(text):
    m = EXIT.search(text or "")
    return int(m.group(1)) if m else None


def count(value):
    return int(value) if isinstance(value, (int, float)) and value > 0 else 0


def use_row(rows, t, call_id, model, i, o, cr, cw, cost=None):
    if not (i or o or cr or cw):
        return
    c = int(round(cost * 1000000)) if isinstance(cost, (int, float)) and cost >= 0 else None
    rows.add(t=t, k="use", id=call_id, m=model if isinstance(model, str) else None,
             i=i or None, o=o or None, cr=cr or None, cw=cw or None, c=c)


class Rows:
    def __init__(self):
        self.out = []

    def add(self, **row):
        clean = {k: v for k, v in row.items() if v is not None and v != ""}
        if "s" in clean:
            clean["s"] = subject(clean["s"])
        self.out.append(clean)


TOOL_KINDS = {
    "bash": "run", "Bash": "run", "BashOutput": None, "KillShell": None,
    "read": "read", "Read": "read", "NotebookRead": "read",
    "edit": "edit", "Edit": "edit", "MultiEdit": "edit", "NotebookEdit": "edit",
    "write": "write", "Write": "write",
    "Grep": "search", "Glob": "search", "grep": "search", "find": "search", "ls": "search", "LS": "search",
    "TodoWrite": None, "todo": None,
}


def tool_row(rows, t, call_id, name, args):
    kind = TOOL_KINDS.get(name, "tool")
    if kind is None:
        return
    args = args if isinstance(args, dict) else {}
    path = args.get("file_path") or args.get("path") or args.get("notebook_path") or ""
    if kind == "run":
        rows.add(t=t, k="run", id=call_id, s=args.get("command") or args.get("cmd") or "")
    elif kind == "read":
        rows.add(t=t, k="read", id=call_id, s=path)
    elif kind == "search":
        rows.add(t=t, k="search", id=call_id, s=args.get("pattern") or path or name)
    elif kind == "edit":
        a = r = 0
        edits = args.get("edits") if isinstance(args.get("edits"), list) else [args]
        for e in edits:
            if isinstance(e, dict):
                da, dr = counts(e.get("old_string", e.get("oldText", "")), e.get("new_string", e.get("newText", "")))
                a, r = a + da, r + dr
        rows.add(t=t, k="edit", id=call_id, s=path, a=a, r=r)
    elif kind == "write":
        content = args.get("content") or ""
        rows.add(t=t, k="write", id=call_id, s=path, a=len(content.splitlines()))
    else:
        detail = args.get("description") or args.get("url") or args.get("query") or args.get("prompt") or ""
        rows.add(t=t, k="tool", id=call_id, s=name + (" " + first_line(detail) if detail else ""))


# ---- Claude Code -------------------------------------------------------------

def claude(rows, entry, pending):
    t = stamp(entry.get("timestamp"))
    kind = entry.get("type")
    message = entry.get("message") or {}
    usage = message.get("usage") if kind == "assistant" and isinstance(message, dict) else None
    # One reply is written once per content block, the last line with the
    # final usage: rv keeps the last row of a message id. A helper agent's
    # calls cost too.
    if isinstance(usage, dict) and message.get("model") != "<synthetic>":
        use_row(rows, t, message.get("id"), message.get("model"), count(usage.get("input_tokens")),
                count(usage.get("output_tokens")), count(usage.get("cache_read_input_tokens")),
                count(usage.get("cache_creation_input_tokens")))
    if entry.get("isSidechain"):
        return
    content = message.get("content")
    if kind == "user":
        if isinstance(content, str) or (isinstance(content, list) and not any(
                isinstance(b, dict) and b.get("type") == "tool_result" for b in content)):
            text = text_of(content)
            if not entry.get("isMeta") and not is_noise_prompt(text):
                rows.add(t=t, k="prompt", s=first_line(text))
            return
        result = entry.get("toolUseResult") if isinstance(entry.get("toolUseResult"), dict) else {}
        for block in content:
            if not isinstance(block, dict) or block.get("type") != "tool_result":
                continue
            call_id = block.get("tool_use_id")
            text = text_of(block.get("content"))
            error = bool(block.get("is_error"))
            code = exit_of(text) if error else None
            started = pending.pop(call_id, None)
            a = r = None
            patch = result.get("structuredPatch")
            if isinstance(patch, list):
                a = r = 0
                for hunk in patch:
                    da, dr = patch_counts("\n".join(hunk.get("lines") or []) if isinstance(hunk, dict) else "")
                    a, r = a + da, r + dr
            rows.add(t=t, k="done", id=call_id, ok=not error, x=code,
                     ms=int((t - started) * 1000) if (t and started) else None, a=a, r=r)
    elif kind == "assistant" and isinstance(content, list):
        for block in content:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "tool_use":
                pending[block.get("id")] = t
                tool_row(rows, t, block.get("id"), block.get("name") or "", block.get("input"))
            elif block.get("type") == "text" and (block.get("text") or "").strip():
                failed = False if entry.get("isApiErrorMessage") else None
                rows.add(t=t, k="said", s=first_line(block.get("text")), ok=failed)
        # A reply that ends the turn (newer Claude Code writes no turn_duration).
        if message.get("stop_reason") == "end_turn":
            rows.add(t=t, k="end")
    elif kind == "system" and entry.get("subtype") == "turn_duration":
        rows.add(t=t, k="end")


# ---- Codex -------------------------------------------------------------------

def codex(rows, entry, pending):
    t = stamp(entry.get("timestamp"))
    kind = entry.get("type")
    p = entry.get("payload") or {}
    ptype = p.get("type")
    if kind == "turn_context" and isinstance(p.get("model"), str):
        pending["model"] = p.get("model")
        # The turn's token rows may come in a later read, which starts with
        # no model: this row names it for them.
        rows.add(t=t, k="use", m=p.get("model"))
        return
    if kind == "event_msg" and ptype == "token_count":
        info = p.get("info") or {}
        last = info.get("last_token_usage") or {}
        total = (info.get("total_token_usage") or {}).get("total_tokens")
        if isinstance(last, dict):
            cached = count(last.get("cached_input_tokens"))
            use_row(rows, t, "tt%d" % count(total) if count(total) else None, pending.get("model"),
                    max(0, count(last.get("input_tokens")) - cached), count(last.get("output_tokens")), cached, 0)
        return
    if kind == "event_msg":
        if ptype == "user_message" and not is_noise_prompt(p.get("message")):
            rows.add(t=t, k="prompt", s=first_line(p.get("message")))
        elif ptype == "agent_message" and (p.get("message") or "").strip():
            rows.add(t=t, k="said", s=first_line(p.get("message")))
        elif ptype in ("task_complete", "turn_complete"):
            rows.add(t=t, k="end")
        elif ptype in ("error", "stream_error") and (p.get("message") or "").strip():
            rows.add(t=t, k="said", s=first_line(p.get("message")), ok=False)
        return
    if kind != "response_item":
        return
    if ptype in ("function_call", "local_shell_call"):
        call_id = p.get("call_id") or p.get("id")
        args = p.get("arguments")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                args = {"cmd": args}
        if ptype == "local_shell_call":
            args = (p.get("action") or {})
        args = args if isinstance(args, dict) else {}
        command = args.get("cmd") or args.get("command")
        if isinstance(command, list):
            command = command[-1] if len(command) >= 3 and command[-2] in ("-lc", "-c") else " ".join(map(str, command))
        name = p.get("name") or "shell"
        pending[call_id] = t
        if name in ("shell", "shell_command", "exec_command", "container.exec", "local_shell") \
                or ptype == "local_shell_call":
            rows.add(t=t, k="run", id=call_id, s=command or "")
        elif name in ("write_stdin",):
            return
        else:
            tool_row(rows, t, call_id, name, args)
    elif ptype == "custom_tool_call" and p.get("name") == "apply_patch":
        call_id = p.get("call_id")
        pending[call_id] = t
        files, current = [], None
        tally = {}
        for line in (p.get("input") or "").splitlines():
            m = re.match(r"\*\*\* (Add|Update|Delete) File: (.+)", line)
            if m:
                current = m.group(2).strip()
                files.append((m.group(1), current))
                tally[current] = [0, 0]
            elif current and line.startswith("+") and not line.startswith("+++"):
                tally[current][0] += 1
            elif current and line.startswith("-") and not line.startswith("---"):
                tally[current][1] += 1
        for verb, path in files[:20]:
            a, r = tally.get(path, [0, 0])
            rows.add(t=t, k="write" if verb == "Add" else "edit", id=call_id, s=path, a=a, r=r)
    elif ptype in ("function_call_output", "custom_tool_call_output"):
        call_id = p.get("call_id")
        out = p.get("output")
        code = ms = None
        if isinstance(out, str):
            try:
                parsed = json.loads(out)
            except ValueError:
                parsed = None
            if isinstance(parsed, dict):
                meta = parsed.get("metadata") or {}
                code = meta.get("exit_code")
                if isinstance(meta.get("duration_seconds"), (int, float)):
                    ms = int(meta["duration_seconds"] * 1000)
                out = parsed.get("output") if isinstance(parsed.get("output"), str) else ""
            if code is None:
                code = exit_of(out)
            w = WALL.search(out or "")
            if ms is None and w:
                ms = int(float(w.group(1)) * 1000)
        started = pending.pop(call_id, None)
        if ms is None and t and started:
            ms = int((t - started) * 1000)
        rows.add(t=t, k="done", id=call_id, ok=(code in (None, 0)), x=code, ms=ms)


# ---- Pi ----------------------------------------------------------------------

def pi(rows, entry, pending):
    if entry.get("type") != "message":
        return
    m = entry.get("message") or {}
    t = stamp(m.get("timestamp")) or stamp(entry.get("timestamp"))
    role = m.get("role")
    content = m.get("content")
    if role == "user":
        text = text_of(content)
        if not is_noise_prompt(text):
            rows.add(t=t, k="prompt", s=first_line(text))
    elif role == "assistant" and isinstance(content, list):
        usage = m.get("usage") if isinstance(m.get("usage"), dict) else {}
        cost = usage.get("cost") if isinstance(usage.get("cost"), dict) else {}
        use_row(rows, t, entry.get("id"), m.get("model"), count(usage.get("input")), count(usage.get("output")),
                count(usage.get("cacheRead")), count(usage.get("cacheWrite")), cost.get("total"))
        for block in content:
            if not isinstance(block, dict):
                continue
            if block.get("type") == "toolCall":
                pending[block.get("id")] = t
                tool_row(rows, t, block.get("id"), block.get("name") or "", block.get("arguments"))
            elif block.get("type") == "text" and (block.get("text") or "").strip():
                rows.add(t=t, k="said", s=first_line(block.get("text")))
        if m.get("stopReason") in ("error", "aborted") and (m.get("errorMessage") or "").strip():
            # The model call failed (no credit, a bad key): the turn ends on it.
            rows.add(t=t, k="said", s=first_line(m.get("errorMessage")), ok=False)
            rows.add(t=t, k="end")
        elif m.get("stopReason") in ("stop", "end_turn"):
            rows.add(t=t, k="end")
    elif role == "toolResult":
        call_id = m.get("toolCallId")
        error = bool(m.get("isError"))
        text = text_of(content)
        started = pending.pop(call_id, None)
        ms = m.get("durationMs") if isinstance(m.get("durationMs"), (int, float)) else (
            int((t - started) * 1000) if (t and started) else None)
        rows.add(t=t, k="done", id=call_id, ok=not error, x=exit_of(text) if error else None,
                 ms=int(ms) if ms is not None else None)
    elif role == "bashExecution":
        rows.add(t=t, k="run", s="! " + (m.get("command") or ""), ok=m.get("exitCode") in (0, None),
                 x=m.get("exitCode"))


def parser_for(path):
    rel = path.split(".rv-seats/", 1)[-1]
    if ".claude/projects/" in rel:
        return claude
    if ".codex/sessions/" in rel:
        return codex
    return pi


def valid(rel):
    return ".." not in rel.split("/") and any(p.match(rel) for p in PATTERNS)


def listing():
    found = []
    cutoff = time.time() - 8 * 86400
    roots = [""] + [".rv-seats/%s/" % s for s in sorted(os.listdir(os.path.join(HOME, ".rv-seats")))] \
        if os.path.isdir(os.path.join(HOME, ".rv-seats")) else [""]
    for root in roots:
        for base, depth in ((".claude/projects", 2), (".codex/sessions", 4), (".pi/agent/sessions", 2)):
            top = os.path.join(HOME, root + base)
            if not os.path.isdir(top) or os.path.islink(top):
                continue
            for here, dirs, names in os.walk(top):
                level = here[len(top):].count(os.sep)
                if level >= depth - 1:
                    dirs[:] = []
                dirs[:] = [d for d in dirs if not os.path.islink(os.path.join(here, d))]
                for name in names:
                    full = os.path.join(here, name)
                    rel = os.path.relpath(full, HOME)
                    if not valid(rel) or os.path.islink(full):
                        continue
                    st = os.stat(full)
                    if st.st_mtime >= cutoff:
                        found.append((st.st_mtime, st.st_size, rel))
    found.sort(reverse=True)
    for mtime, size, rel in found[:40]:
        print("file\t%d\t%d\t%s" % (size, int(mtime), rel))
    return 0


def read(rel, offset):
    if not valid(rel):
        return 1
    full = os.path.join(HOME, rel)
    if os.path.islink(full) or not os.path.isfile(full):
        return 3
    size = os.path.getsize(full)
    if offset > size:
        offset = 0
    with open(full, "rb") as handle:
        handle.seek(offset)
        data = handle.read(MAX_READ)
    end = data.rfind(b"\n")
    if end < 0:
        if len(data) == MAX_READ:
            # One line longer than a whole read: skip past it.
            with open(full, "rb") as handle:
                handle.seek(offset + len(data))
                while True:
                    more = handle.read(MAX_READ)
                    cut = more.find(b"\n")
                    if cut >= 0 or not more:
                        nxt = handle.tell() - len(more) + (cut + 1 if cut >= 0 else 0)
                        break
            print("chunk\t%d\t%d" % (nxt, size))
            return 0
        print("chunk\t%d\t%d" % (offset, size))
        return 0
    rows, pending, parse = Rows(), {}, parser_for(rel)
    for raw in data[: end + 1].splitlines():
        try:
            entry = json.loads(raw)
        except ValueError:
            continue
        if isinstance(entry, dict):
            try:
                parse(rows, entry, pending)
            except Exception:
                continue
    print("chunk\t%d\t%d" % (offset + end + 1, size))
    for row in rows.out:
        print("row\t" + json.dumps(row, separators=(",", ":"), ensure_ascii=False))
    return 0


def main(words):
    if not words:
        return listing()
    if len(words) == 2 and words[1].isdigit() and len(words[1]) <= 15:
        return read(words[0], int(words[1]))
    print("rv-box-steps: takes nothing, or <path> <offset>", file=sys.stderr)
    return 1


sys.exit(main(sys.argv[1:]))

"""#
}

/// One agent session log in the guest home, named relative to it as the
/// guest lists it: a Claude Code, Codex or Pi log, under a joining seat's
/// home (`.rv-seats/<seat>/`) or not. Nothing else reaches the guest, which
/// checks again.
package struct BoxStepsLog: Equatable, Hashable, Sendable {
    package enum Agent: String, Sendable { case claude, codex, pi }

    package let path: String
    package let agent: Agent
    /// The joining seat whose home holds it; nil for the main home.
    package let seat: String?

    package init?(_ raw: String) {
        guard raw.utf8.count <= 512, raw.hasPrefix("/") == false else { return nil }
        var parts = raw.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var seat: String?
        if parts.first == ".rv-seats" {
            guard parts.count > 2, Self.isSeatWord(parts[1]) else { return nil }
            seat = parts[1]
            parts.removeFirst(2)
        }
        guard parts.allSatisfy(Self.isWord), let name = parts.last, name.hasSuffix(".jsonl") else { return nil }
        switch parts.count {
        case 4 where parts[0] == ".claude" && parts[1] == "projects": agent = .claude
        case 6 where parts[0] == ".codex" && parts[1] == "sessions" && Self.isDigits(parts[2], 4)
            && Self.isDigits(parts[3], 2) && Self.isDigits(parts[4], 2) && name.hasPrefix("rollout-"):
            agent = .codex
        case 5 where parts[0] == ".pi" && parts[1] == "agent" && parts[2] == "sessions": agent = .pi
        default: return nil
        }
        self.path = raw
        self.seat = seat
    }

    /// A name part: letters, digits and `._=+-:`, not `.` or `..`, not empty.
    static func isWord(_ part: String) -> Bool {
        guard part.isEmpty == false, part != ".", part != "..", part.utf8.count <= 200 else { return false }
        return part.utf8.allSatisfy { byte in
            (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                || byte == 0x2E || byte == 0x5F || byte == 0x3D || byte == 0x2B || byte == 0x2D || byte == 0x3A
        }
    }

    static func isSeatWord(_ part: String) -> Bool {
        part.isEmpty == false && part.hasPrefix("-") == false
            && part.utf8.allSatisfy { (0x30...0x39).contains($0) || (0x61...0x7A).contains($0) || $0 == 0x5F || $0 == 0x2D }
    }

    static func isDigits(_ part: String, _ count: Int) -> Bool {
        part.utf8.count == count && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }
}

/// A byte offset into a log, as the guest takes it: digits only, at most
/// 15 of them, no sign, no leading zero but `0` itself.
package struct BoxStepsOffset: Equatable, Hashable, Sendable {
    package let value: Int

    package init?(_ value: Int) {
        guard value >= 0, value < 1_000_000_000_000_000 else { return nil }
        self.value = value
    }

    package init?(word: String) {
        let bytes = Array(word.utf8)
        guard (1...15).contains(bytes.count), bytes.allSatisfy({ (0x30...0x39).contains($0) }),
            bytes.count == 1 || bytes[0] != 0x30, let value = Int(word)
        else { return nil }
        self.init(value)
    }

    package var word: String { String(value) }
}

/// What the guest said: the logs it lists, or one read of a log.
package enum BoxStepsAnswer: Equatable, Sendable {
    /// One log: its size and last change (unix seconds).
    package struct Listed: Equatable, Sendable {
        package let log: BoxStepsLog
        package let bytes: Int
        package let modified: Int
    }

    case listed([Listed])
    /// Rows (each one JSON object, as the guest wrote it) and where the
    /// next read starts.
    case read(next: Int, size: Int, rows: [String])

    /// Reads `stdout` of a listing (`read == false`) or of a read. Lines
    /// that do not read are dropped; a read with no chunk line is nil.
    package static func parse(_ stdout: String, read: Bool) -> BoxStepsAnswer? {
        var listed: [Listed] = []
        var chunk: (Int, Int)?
        var rows: [String] = []
        for line in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "file" where read == false && fields.count == 4:
                guard let bytes = Int(fields[1]), let modified = Int(fields[2]), let log = BoxStepsLog(fields[3])
                else { continue }
                listed.append(Listed(log: log, bytes: bytes, modified: modified))
            case "chunk" where read && fields.count == 3:
                guard let next = Int(fields[1]), let size = Int(fields[2]) else { continue }
                chunk = (next, size)
            case "row" where read && chunk != nil:
                let row = String(line.dropFirst(4))
                if row.hasPrefix("{"), row.hasSuffix("}"), row.utf8.count <= 2048 { rows.append(row) }
            default:
                continue
            }
        }
        if read {
            guard let chunk else { return nil }
            return .read(next: chunk.0, size: chunk.1, rows: rows)
        }
        return .listed(listed)
    }
}

/// Where the Mac keeps what the box's agents did, so rv term shows it live
/// and after the box ends: the project's holder mirrors each session log's
/// rows into `<state root>/steps/<project id>/` (owner-only, kept 7 days),
/// one file per log plus the offsets already read. rv term only reads.
package enum BoxStepsRecord {
    package static let keepSeconds = 7 * 86_400
    /// A mirror that grows past this stops growing (a runaway log).
    package static let maximumFileBytes = 20 << 20
    package static let offsetsName = "offsets.tsv"
    /// The project folder the box runs on, one line (`rv usage` rows).
    package static let folderName = "folder"
    /// Reads of one log per pull, at most 1 MiB of log each.
    package static let readsPerPull = 16

    package static func directory(stateRoot: String, project: BoxProjectID) -> String {
        "\(stateRoot)/steps/\(project.rawValue)"
    }

    /// One file name per log: its path with `/` as `~`, which no log word holds.
    package static func fileName(_ log: BoxStepsLog) -> String {
        log.path.split(separator: "/", omittingEmptySubsequences: false).joined(separator: "~")
    }

    package static func log(fileName: String) -> BoxStepsLog? {
        BoxStepsLog(fileName.split(separator: "~", omittingEmptySubsequences: false).joined(separator: "/"))
    }

    /// Where the next read of a listed log starts, or nil when there is
    /// nothing new. A log smaller than what was read was replaced: its
    /// mirror starts over.
    package static func next(_ listed: BoxStepsAnswer.Listed, offset: Int?) -> (from: Int, restart: Bool)? {
        let at = offset ?? 0
        if listed.bytes < at { return (0, true) }
        return listed.bytes > at ? (at, false) : nil
    }

    /// The offsets file's text, and back: `<log path> <TAB> <offset>` a
    /// line. Only logs that read as logs.
    package static func encode(_ offsets: [String: Int]) -> String {
        offsets.filter { BoxStepsLog($0.key) != nil && $0.value >= 0 }.sorted { $0.key < $1.key }
            .map { "\($0.key)\t\($0.value)\n" }.joined()
    }

    package static func decode(_ text: String) -> [String: Int] {
        var offsets: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, BoxStepsLog(parts[0]) != nil, let value = Int(parts[1]), value >= 0 else { continue }
            offsets[parts[0]] = value
        }
        return offsets
    }
}
