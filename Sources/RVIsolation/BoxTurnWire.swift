/// `rv undo` in the box: the Mac asks the project's holder to run one
/// fixed `rv-box-turns` verb in the guest, as the guest user, and hears its
/// output and exit status. Turns are recorded in the guest after every
/// agent turn (Claude Code's Stop hook, Codex's notify) and when a session
/// starts (the holder), in a shadow git repository beside the tree
/// (`Packages/rv-microvm/image/guest-init/rv-box-turns`).
///
/// This file is compiled into two modules: `RVMicroVMCore/BoxTurnWire.swift`
/// in `Packages/rv-microvm` is a symlink to it. Keep it pure: no imports,
/// no I/O.

/// What `rv-box-turns` is asked to do. The Mac may ask for every verb but
/// ``start``, the holder's own at a session's start. ``diff``, ``stat``,
/// ``preview``, ``restore`` and ``rewind`` take words (a span, a turn
/// number, a path): those travel only as a ``BoxTurnCall``.
package enum BoxTurnVerb: String, Codable, Equatable, Sendable, CaseIterable {
    case list
    case undo
    case start
    /// Busy or idle since when, and what changed since the newest
    /// checkpoint (`rv term`). Reads only: records nothing.
    case now
    /// Every busy and idle mark (`rv term`): a turn that changed no
    /// files leaves no checkpoint. Reads only.
    case log
    /// The newest OpenCode run receipt's summary (`rv opencode`'s receipt
    /// on the way home): read only, a fixed script, no image change.
    case runs
    /// What the agents did (rv term, ``BoxStepsWire``): with no words, the
    /// session logs in the guest home; with a log and an offset, its new
    /// lines as short rows. Read only, a fixed script, no image change.
    case steps
    /// rv term's control center (``BoxTurnCall``). A unified diff of a
    /// span. Reads only.
    case diff
    /// The same span as files with line counts. Reads only.
    case stat
    /// What ``rewind`` to a turn would take back. Reads only.
    case preview
    /// One file back as it was before a turn, the newer state set aside.
    case restore
    /// Back to a turn's end in one step, the dropped checkpoints kept.
    case rewind
    /// Brings back what the most recent undo or rewind took back.
    case redo

    /// Where the agent image installs the script.
    package static let guestPath = "/usr/local/bin/rv-box-turns"
    /// `rv-box-turns undo`: there was no turn to rewind.
    package static let nothingStatus: Int32 = 3
    /// `rv-microvm turn`: no holder answers, so the box is not running.
    package static let notRunningStatus: Int32 = 69

    /// Guest argv for the main seat. Fixed words only: nothing from the
    /// request reaches it.
    package var guestArguments: [String] { guestArguments(seat: nil) }

    /// Guest argv for `seat` (a joining agent's ``BoxAgentSeat/seatName``,
    /// nil for the main seat). Each seat keeps its own turn record. The
    /// start checkpoint finds its seat from the working directory the
    /// holder runs it in. A seat name rv does not make reads as `invalid`,
    /// which the guest refuses. A verb that takes words gets none here and
    /// the guest refuses it: ``BoxTurnCall/guestArguments(seat:)`` adds them.
    package func guestArguments(seat: String?) -> [String] {
        let chosen: [String]
        if let seat, self != .start {
            chosen = BoxAgentSeat.isSeatName(seat) ? ["--seat", seat] : ["--seat", "invalid"]
        } else {
            chosen = []
        }
        switch self {
        case .list: return [Self.guestPath] + chosen + ["list"]
        case .undo: return [Self.guestPath] + chosen + ["undo"]
        case .now: return [Self.guestPath] + chosen + ["now"]
        case .log: return [Self.guestPath] + chosen + ["log"]
        case .start: return [Self.guestPath, "checkpoint", "start"]
        case .runs: return ["/bin/sh", "-c", Self.runsScript]
        case .steps: return BoxStepsWire.guestArguments
        case .diff, .stat, .preview, .restore, .rewind, .redo: return [Self.guestPath] + chosen + [rawValue]
        }
    }

    /// Whether the verb needs words after it (``BoxTurnCall``).
    package var takesWords: Bool {
        switch self {
        case .diff, .stat, .preview, .restore, .rewind: true
        case .list, .undo, .start, .now, .log, .runs, .steps, .redo: false
        }
    }

    /// Where rv's OpenCode plugin writes run receipts in the guest
    /// (`BoxOpenCodeHome.guestReceipts`).
    package static let receiptsDirectory = "/rv/project/.rv-runs"

    /// The newest receipt of a person's session (its `start` row names no
    /// parent): its first row, how many turns ended, and the last usage
    /// row, each tagged and capped. Nothing when there is none.
    package static let runsScript = [
        "for f in $(ls -t \(receiptsDirectory)/opencode-*.jsonl 2>/dev/null); do",
        "first=$(head -n 1 \"$f\" | head -c 4096);",
        "case \"$first\" in *'\"parentID\"'*) continue ;; esac;",
        "printf 'start\\t%s\\n' \"$first\";",
        "printf 'turns\\t%s\\n' \"$(grep -c '\"type\":\"turn\"' \"$f\")\";",
        "printf 'usage\\t%s\\n' \"$(grep '\"type\":\"usage\"' \"$f\" | tail -n 1 | head -c 4096)\";",
        "exit 0;",
        "done; exit 0",
    ].joined(separator: " ")

    /// A verb the Mac may send over the holder socket, or nil.
    package static func requested(_ raw: String?) -> BoxTurnVerb? {
        guard let raw, let verb = BoxTurnVerb(rawValue: raw), verb != .start else { return nil }
        return verb
    }

    /// The hook command an agent's settings run after each turn. The test
    /// keeps an older image (no script yet) from failing every turn.
    package static let hookCommand = "[ ! -x \(guestPath) ] || \(guestPath) checkpoint turn"
    /// The same, for a session's start (Claude Code's SessionStart).
    package static let startHookCommand = "[ ! -x \(guestPath) ] || \(guestPath) checkpoint start"
    /// A turn began (Claude Code's UserPromptSubmit): the seat is busy. An
    /// image whose script has no `mark` prints its usage and the test
    /// keeps the hook from failing the prompt.
    package static let busyHookCommand = "[ ! -x \(guestPath) ] || \(guestPath) mark busy 2>/dev/null || true"
}

/// A turn in the record as `rv-box-turns list` numbers it: 1 is the
/// newest, at most 9999. The guest checks it is in range.
package struct BoxTurnNumber: Equatable, Hashable, Sendable {
    package static let range = 1...9999
    package let value: Int

    package init?(_ value: Int) {
        guard Self.range.contains(value) else { return nil }
        self.value = value
    }

    /// Digits only, no sign, no leading zero, no space: the one spelling
    /// ``word`` gives back.
    package init?(word: String) {
        let bytes = Array(word.utf8)
        guard (1...4).contains(bytes.count), bytes.allSatisfy({ (0x30...0x39).contains($0) }), bytes[0] != 0x30,
            let value = Int(word)
        else { return nil }
        self.init(value)
    }

    package var word: String { String(value) }
}

/// One entry of a box's tree, named relative to it, as the guest takes it
/// (`is_tree_path` in `rv-box-turns`): not empty, at most 1024 bytes, no
/// leading `/` or `-`, no empty, `.` or `..` part, no `.git` part in any
/// case, no control character (newline, tab, escape, NUL, DEL, C1).
package struct BoxTurnPath: Equatable, Hashable, Sendable {
    package static let maximumBytes = 1024
    package let value: String

    package init?(_ raw: String) {
        guard raw.isEmpty == false, raw.utf8.count <= Self.maximumBytes, raw.hasPrefix("/") == false,
            raw.hasPrefix("-") == false,
            raw.unicodeScalars.allSatisfy({ $0.value >= 0x20 && !(0x7F...0x9F).contains($0.value) })
        else { return nil }
        for part in raw.split(separator: "/", omittingEmptySubsequences: false) {
            guard part.isEmpty == false, part != ".", part != "..", part.lowercased() != ".git" else { return nil }
        }
        value = raw
    }
}

/// What a diff or stat covers: what turn n changed (its checkpoint against
/// the one before), what changed since the newest checkpoint (``now``),
/// or everything since where the record starts (``all``), the tree as it is.
package enum BoxTurnSpan: Equatable, Hashable, Sendable {
    case turn(BoxTurnNumber)
    case now
    case all

    package var words: [String] {
        switch self {
        case .turn(let number): ["turn", number.word]
        case .now: ["now"]
        case .all: ["all"]
        }
    }

    /// The span `words` begins with, and the words after it.
    static func read(_ words: ArraySlice<String>) -> (span: BoxTurnSpan, rest: ArraySlice<String>)? {
        switch words.first {
        case "turn":
            guard words.count >= 2, let number = BoxTurnNumber(word: words[words.startIndex + 1]) else { return nil }
            return (.turn(number), words.dropFirst(2))
        case "now": return (.now, words.dropFirst())
        case "all": return (.all, words.dropFirst())
        default: return nil
        }
    }
}

/// One ``BoxTurnVerb`` with its words, for the guest. The words are built
/// only from typed, validated values (``BoxTurnSpan``, ``BoxTurnNumber``,
/// ``BoxTurnPath``); a request's words are read back into those types and
/// must spell the same, or there is no call. The guest checks them again.
package struct BoxTurnCall: Equatable, Sendable {
    package let verb: BoxTurnVerb
    /// After the verb, in the guest's order.
    package let words: [String]
    /// The turn a restore, preview or rewind names.
    package let turn: BoxTurnNumber?

    private init(_ verb: BoxTurnVerb, _ words: [String] = [], turn: BoxTurnNumber? = nil) {
        self.verb = verb
        self.words = words
        self.turn = turn
    }

    /// A verb that takes no words; nil for one that does.
    package init?(_ verb: BoxTurnVerb) {
        guard verb.takesWords == false else { return nil }
        self.init(verb, [])
    }

    package static let list = BoxTurnCall(.list, [])
    package static let undo = BoxTurnCall(.undo, [])
    package static let start = BoxTurnCall(.start, [])
    package static let now = BoxTurnCall(.now, [])
    package static let log = BoxTurnCall(.log, [])
    package static let runs = BoxTurnCall(.runs, [])
    /// `steps`: the agent session logs in the guest home.
    package static let steps = BoxTurnCall(.steps, [])

    /// `steps <log> <offset>`: one log's rows after `offset`.
    package static func steps(_ log: BoxStepsLog, from offset: BoxStepsOffset) -> BoxTurnCall {
        BoxTurnCall(.steps, [log.path, offset.word])
    }
    package static let redo = BoxTurnCall(.redo, [])

    /// `diff <span> [<path>]`: a unified diff, of one path when given.
    package static func diff(_ span: BoxTurnSpan, path: BoxTurnPath? = nil) -> BoxTurnCall {
        BoxTurnCall(.diff, span.words + (path.map { [$0.value] } ?? []))
    }

    /// `stat <span>`: files with line counts.
    package static func stat(_ span: BoxTurnSpan) -> BoxTurnCall { BoxTurnCall(.stat, span.words) }

    /// `preview <n>`: what rewinding to the end of turn n takes back.
    package static func preview(_ turn: BoxTurnNumber) -> BoxTurnCall {
        BoxTurnCall(.preview, [turn.word], turn: turn)
    }

    /// `restore <n> <path>`: one file as it was before turn n.
    package static func restore(_ turn: BoxTurnNumber, path: BoxTurnPath) -> BoxTurnCall {
        BoxTurnCall(.restore, [turn.word, path.value], turn: turn)
    }

    /// `rewind <n>`: back to the end of turn n.
    package static func rewind(_ turn: BoxTurnNumber) -> BoxTurnCall {
        BoxTurnCall(.rewind, [turn.word], turn: turn)
    }

    /// The call a request names, or nil: never ``BoxTurnVerb/start``, and
    /// only words that read back into their types and spell the same.
    package static func requested(_ raw: String?, words: [String]) -> BoxTurnCall? {
        guard let verb = BoxTurnVerb.requested(raw), words.count <= 3 else { return nil }
        let call: BoxTurnCall?
        switch verb {
        case .diff:
            guard let read = BoxTurnSpan.read(words[...]), read.rest.count <= 1 else { return nil }
            if let raw = read.rest.first {
                call = BoxTurnPath(raw).map { diff(read.span, path: $0) }
            } else {
                call = diff(read.span)
            }
        case .stat:
            guard let read = BoxTurnSpan.read(words[...]), read.rest.isEmpty else { return nil }
            call = stat(read.span)
        case .preview, .rewind:
            guard words.count == 1, let number = BoxTurnNumber(word: words[0]) else { return nil }
            call = verb == .preview ? preview(number) : rewind(number)
        case .restore:
            guard words.count == 2, let number = BoxTurnNumber(word: words[0]), let path = BoxTurnPath(words[1])
            else { return nil }
            call = restore(number, path: path)
        case .steps:
            if words.isEmpty {
                call = steps
            } else {
                guard words.count == 2, let log = BoxStepsLog(words[0]), let offset = BoxStepsOffset(word: words[1])
                else { return nil }
                call = steps(log, from: offset)
            }
        case .list, .undo, .start, .now, .log, .runs, .redo:
            call = words.isEmpty ? BoxTurnCall(verb) : nil
        }
        guard let call, call.words == words else { return nil }
        return call
    }

    /// Guest argv: the verb's (``BoxTurnVerb/guestArguments(seat:)``),
    /// then the words.
    package func guestArguments(seat: String?) -> [String] {
        verb.guestArguments(seat: seat) + words
    }
}

extension BoxAttachRequest {
    /// A turn request is schema 2: a holder from before turns checks for 1
    /// and refuses it, rather than start it as an agent.
    package static let turnSchema = 2

    /// The request `rv-microvm turn` sends: `turn` is the verb, or
    /// `<verb>@<seat>` for a joining agent's seat, which a holder from
    /// before seats refuses rather than run on the main seat.
    package static func turn(project: String, verb: BoxTurnVerb, seat: String? = nil) -> BoxAttachRequest {
        var request = BoxAttachRequest(
            project: project, image: "", agent: "rv-turns", command: [], environment: [], terminal: false,
            relayPorts: [], publishPorts: [])
        request.schema = turnSchema
        request.turn = seat.map { "\(verb.rawValue)@\($0)" } ?? verb.rawValue
        return request
    }

    /// The same for a call with words: they travel in `turnWords`. A
    /// holder from before them knows none of their verbs and refuses.
    package static func turn(project: String, call: BoxTurnCall, seat: String? = nil) -> BoxAttachRequest {
        var request = turn(project: project, verb: call.verb, seat: seat)
        request.turnWords = call.words.isEmpty ? nil : call.words
        return request
    }

    /// The verb of a well-formed turn request, or nil.
    package var turnVerb: BoxTurnVerb? { turnTarget?.verb }

    /// The verb, call and seat (nil: the main seat) of a well-formed turn
    /// request, or nil. A seat must be a name rv makes, and the words must
    /// read as the verb's (``BoxTurnCall/requested(_:words:)``).
    package var turnTarget: (verb: BoxTurnVerb, seat: String?, call: BoxTurnCall)? {
        guard schema == Self.turnSchema, command.isEmpty, environment.isEmpty, homeStage == nil, let turn else {
            return nil
        }
        let parts = turn.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let call = BoxTurnCall.requested(parts[0], words: turnWords ?? []) else { return nil }
        guard parts.count == 2 else { return (call.verb, nil, call) }
        guard BoxAgentSeat.isSeatName(parts[1]) else { return nil }
        return (call.verb, parts[1], call)
    }

    /// `--seat` of `rv undo` as a seat name: `rv/codex-1` or `codex-1`;
    /// nil, `main` or the empty word for the main seat. A failure for
    /// anything else.
    package static func turnSeat(_ raw: String?) -> Result<String?, TurnSeatRefusal> {
        guard let raw, raw.isEmpty == false, raw != "main" else { return .success(nil) }
        let name = raw.hasPrefix("rv/") ? String(raw.dropFirst(3)) : raw
        return BoxAgentSeat.isSeatName(name) ? .success(name) : .failure(TurnSeatRefusal(raw: raw))
    }

    package struct TurnSeatRefusal: Error, Equatable, Sendable {
        package let raw: String
    }
}
