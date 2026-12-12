import Foundation

/// The Mac half of `rv undo` in a box (``BoxTurnVerb``): which open box
/// the folder belongs to, the helper call, and what the guest's answer
/// means. Pure; `UndoTurns` in RVCLI runs it.

/// One recorded turn, as `rv-box-turns list` or `undo` reports it. The
/// names come from the guest: show them through a terminal-safe filter.
package struct BoxTurn: Equatable, Sendable {
    package enum Kind: String, Equatable, Sendable {
        /// An agent turn ended (the agent's end-of-turn hook).
        case turn
        /// A box session started (what an agent without hooks did since).
        case start
        case other
    }

    /// 1 is the newest.
    package var number: Int
    package var recordedAt: Date
    package var kind: Kind
    package var files: Int
    /// Up to three changed names, git-quoted when unusual (a name with a
    /// comma in it reads as two; they are only shown).
    package var names: [String]

    package init(number: Int, recordedAt: Date, kind: Kind, files: Int, names: [String]) {
        self.number = number
        self.recordedAt = recordedAt
        self.kind = kind
        self.files = files
        self.names = names
    }
}

/// A seat as `rv-box-turns now` reports it (``BoxTurnVerb/now``), for
/// `rv term`: busy (a turn began) or idle (a turn ended) since when, and
/// what changed since the newest checkpoint. The names come from the
/// guest: show them through a terminal-safe filter.
/// One busy (a turn began) or idle (a turn ended) mark from the guest.
package struct BoxTurnMark: Equatable, Sendable {
    package var busy: Bool
    package var at: Date

    package init(busy: Bool, at: Date) {
        self.busy = busy
        self.at = at
    }
}

package struct BoxTurnNow: Equatable, Sendable {
    package enum State: String, Equatable, Sendable {
        case busy
        case idle
        /// No turn began or ended since the box's image could say.
        case unknown
    }

    package var state: State
    /// Nil when the state is unknown.
    package var since: Date?
    /// Files changed since the newest checkpoint.
    package var files: Int
    /// Up to three of them, as ``BoxTurn/names``.
    package var names: [String]

    package init(state: State, since: Date?, files: Int, names: [String]) {
        self.state = state
        self.since = since
        self.files = files
        self.names = names
    }
}

/// `rv-box-turns diff` (``BoxTurnCall/diff(_:path:)``): git's unified diff
/// as the guest wrote it, from the guest: show it through a terminal-safe
/// filter (it can hold escapes and any byte of the project's files).
package struct BoxTurnDiff: Equatable, Sendable {
    /// Whole lines only: a cut diff loses its partial last line here.
    package var text: String
    /// The guest's budget ran out: more changed than ``text`` shows.
    package var cut: Bool

    package init(text: String, cut: Bool) {
        self.text = text
        self.cut = cut
    }
}

/// One file of a stat: lines added and removed, nil for a binary file.
package struct BoxTurnFileStat: Equatable, Sendable {
    /// As ``BoxTurn/names``: git-quoted when unusual.
    package var name: String
    package var added: Int?
    package var removed: Int?

    package init(name: String, added: Int?, removed: Int?) {
        self.name = name
        self.added = added
        self.removed = removed
    }
}

/// `rv-box-turns stat`: how many files changed, and as many of them as fit.
package struct BoxTurnStat: Equatable, Sendable {
    package var files: Int
    package var listed: [BoxTurnFileStat]

    package init(files: Int, listed: [BoxTurnFileStat]) {
        self.files = files
        self.listed = listed
    }

    /// Fewer listed than changed: the guest's budget ran out.
    package var cut: Bool { listed.count < files }
}

/// `rv-box-turns preview <n>`: what rewinding to the end of turn n takes
/// back. Changes nothing.
package struct BoxTurnPreview: Equatable, Sendable {
    package var turn: Int
    /// Turns taken back: n - 1.
    package var turnsBack: Int
    /// Files changed since the newest checkpoint, set aside by a rewind.
    package var changedSince: Int
    /// The turns taken back, newest first, as many as fit (numbered as
    /// ``BoxTurnOutcome/listed(_:)``).
    package var turns: [BoxTurn]
    /// The tree as it is against the end of turn n.
    package var stat: BoxTurnStat

    package init(turn: Int, turnsBack: Int, changedSince: Int, turns: [BoxTurn], stat: BoxTurnStat) {
        self.turn = turn
        self.turnsBack = turnsBack
        self.changedSince = changedSince
        self.turns = turns
        self.stat = stat
    }
}

/// What a restore, rewind or redo in a box came to. `setAside`: files
/// changed since the newest checkpoint, kept in the box's turn record
/// first (nil: none).
package enum BoxTurnChange: Equatable, Sendable {
    /// The file was written back (`removed` false) or removed.
    case restored(turn: Int, removed: Bool, setAside: Int?)
    case rewound(turns: Int, files: Int, names: [String], setAside: Int?)
    case redone(turns: Int, files: Int, names: [String], setAside: Int?)
    /// Nothing to do: the file is already so, nothing newer, nothing to redo.
    case nothing
    case notRunning
    /// Anything else. Nothing claims a change the guest did not report.
    case failed(String)
}

/// What one `rv undo` in a box came to.
package enum BoxTurnOutcome: Equatable, Sendable {
    case listed([BoxTurn])
    /// The last turn was rewound. `setAside`: files changed since it, kept
    /// in the box's turn record rather than lost (nil: none).
    case undone(BoxTurn, setAside: Int?)
    /// No turn to rewind.
    case nothing
    /// No holder answers: no agent runs in the box.
    case notRunning
    /// Anything else, with the guest's or helper's words. Nothing claims
    /// success that the guest did not report.
    case failed(String)
}

package enum BoxTurns {
    /// Lines read from the guest's answer at most.
    static let maximumLines = 64
    static let maximumNameLength = 512

    /// The open box `workingDirectory` (canonical) belongs to: the nearest
    /// folder, itself or above, whose project has a holder socket.
    package static func target(
        canonicalWorkingDirectory: String, uid: UInt32, isSocket: (String) -> Bool
    ) -> (project: String, id: BoxProjectID)? {
        guard canonicalWorkingDirectory.hasPrefix("/") else { return nil }
        var path = canonicalWorkingDirectory
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        while path != "/" && path.isEmpty == false {
            if let id = BoxProjectIdentity.id(forCanonicalProject: path),
                isSocket(BoxHolderPaths.socket(uid: uid, project: id))
            {
                return (path, id)
            }
            guard let slash = path.lastIndex(of: "/") else { break }
            path = slash == path.startIndex ? "/" : String(path[..<slash])
        }
        return nil
    }

    /// argv for the helper: `rv-microvm turn --box-id <id> --workspace
    /// <project> [--seat <seat>] <verb>`; no `--seat` for the main seat.
    package static func helperArguments(
        helper: String, id: BoxProjectID, project: String, verb: BoxTurnVerb, seat: String? = nil
    ) -> [String] {
        [helper, "turn", "--box-id", id.rawValue, "--workspace", project] + (seat.map { ["--seat", $0] } ?? [])
            + [verb.rawValue]
    }

    /// The same for a call with words: `-- <verb> <words...>` after the
    /// options, so no word reads as an option or a help request.
    package static func helperArguments(
        helper: String, id: BoxProjectID, project: String, call: BoxTurnCall, seat: String? = nil
    ) -> [String] {
        guard call.words.isEmpty == false else {
            return helperArguments(helper: helper, id: id, project: project, verb: call.verb, seat: seat)
        }
        return [helper, "turn", "--box-id", id.rawValue, "--workspace", project] + (seat.map { ["--seat", $0] } ?? [])
            + ["--", call.verb.rawValue] + call.words
    }

    /// The helper's exit and output, read as untrusted.
    package static func outcome(verb: BoxTurnVerb, status: Int32, stdout: String, stderr: String) -> BoxTurnOutcome {
        if status == BoxTurnVerb.notRunningStatus { return .notRunning }
        let lines = stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count <= maximumLines else { return .failed("the box answered with more than rv reads") }
        switch (verb, status) {
        case (.list, 0):
            var turns: [BoxTurn] = []
            for line in lines {
                guard let turn = turn(line, tag: "turn", numbered: true), turn.number == turns.count + 1 else {
                    return .failed("the box's turn list could not be read")
                }
                turns.append(turn)
            }
            return .listed(turns)
        case (.undo, 0):
            var aside: Int?
            var rest = lines[...]
            if let first = rest.first, first.hasPrefix("aside\t") {
                guard let count = Int(first.dropFirst("aside\t".count)), count >= 0 else {
                    return .failed("the box's answer could not be read; look at the tree before going on")
                }
                aside = count
                rest = rest.dropFirst()
            }
            guard rest.count == 1, let line = rest.first, let undone = turn(line, tag: "undone", numbered: false) else {
                return .failed("the box's answer could not be read; look at the tree before going on")
            }
            return .undone(undone, setAside: aside)
        case (.undo, BoxTurnVerb.nothingStatus):
            return .nothing
        default:
            let said = stderr.split(separator: "\n").last.map(String.init) ?? ""
            return .failed(said.isEmpty ? "the box's turn record answered \(status)" : said)
        }
    }

    /// The helper's answer to ``BoxTurnVerb/now``, read as untrusted: one
    /// `now <state> <time or empty> <files> <names>` line, tab-separated,
    /// and status 0. Nil for anything else: a box that is not running, an
    /// older image, a refusal or a line that does not read.
    package static func now(status: Int32, stdout: String) -> BoxTurnNow? {
        guard status == 0 else { return nil }
        let lines = stdout.split(separator: "\n", omittingEmptySubsequences: true)
        guard lines.count == 1 else { return nil }
        let fields = lines[0].split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 5, fields[0] == "now", let state = BoxTurnNow.State(rawValue: fields[1]),
            let files = Int(fields[3]), files >= 0, fields[4].count <= maximumNameLength
        else { return nil }
        let since: Date?
        switch (state, Int64(fields[2])) {
        case (.unknown, _):
            guard fields[2].isEmpty else { return nil }
            since = nil
        case (_, let time?) where time >= 0:
            since = Date(timeIntervalSince1970: TimeInterval(time))
        default:
            return nil
        }
        let names = fields[4].isEmpty ? [] : fields[4].components(separatedBy: ", ")
        guard names.count <= 3, names.count <= files else { return nil }
        return BoxTurnNow(state: state, since: since, files: files, names: names)
    }

    /// `rv-box-turns log`: `mark <TAB> <busy|idle> <TAB> <time>` lines,
    /// oldest first. Nil when it failed or a line does not read.
    package static func marks(status: Int32, stdout: String) -> [BoxTurnMark]? {
        guard status == 0 else { return nil }
        var marks: [BoxTurnMark] = []
        for line in stdout.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3, fields[0] == "mark", let time = Int64(fields[2]), time >= 0 else { return nil }
            let busy: Bool
            switch fields[1] {
            case "busy": busy = true
            case "idle": busy = false
            default: return nil
            }
            marks.append(BoxTurnMark(busy: busy, at: Date(timeIntervalSince1970: TimeInterval(time))))
        }
        return marks
    }

    /// The most of the guest's answer the control center's verbs read:
    /// the guest keeps within 12000 bytes, the holder 16 KiB.
    static let maximumAnswerBytes = 16_384
    /// A stat's or preview's name, git-quoted: a 1024-byte path at most,
    /// four bytes for each when every byte is escaped.
    static let maximumQuotedNameLength = 4_200

    /// `rv-box-turns diff`: a `diff <TAB> complete|cut` line, then git's
    /// diff. Status 3 (no record yet) reads as an empty diff. Nil for
    /// anything else.
    package static func diff(status: Int32, stdout: String) -> BoxTurnDiff? {
        if status == BoxTurnVerb.nothingStatus, stdout == "nothing\n" || stdout == "nothing" {
            return BoxTurnDiff(text: "", cut: false)
        }
        guard status == 0, stdout.utf8.count <= maximumAnswerBytes,
            let newline = stdout.firstIndex(of: "\n")
        else { return nil }
        let cut: Bool
        switch stdout[..<newline] {
        case "diff\tcomplete": cut = false
        case "diff\tcut": cut = true
        default: return nil
        }
        var text = String(stdout[stdout.index(after: newline)...])
        if cut, text.hasSuffix("\n") == false {
            text = text.lastIndex(of: "\n").map { String(text[...$0]) } ?? ""
        }
        return BoxTurnDiff(text: text, cut: cut)
    }

    /// `rv-box-turns stat`: a `stat <files> <listed>` line and `listed`
    /// `file <added> <removed> <name>` lines. Status 3 (no record yet)
    /// reads as no files. Nil for anything else.
    package static func stat(status: Int32, stdout: String) -> BoxTurnStat? {
        if status == BoxTurnVerb.nothingStatus, stdout == "nothing\n" || stdout == "nothing" {
            return BoxTurnStat(files: 0, listed: [])
        }
        guard status == 0, stdout.utf8.count <= maximumAnswerBytes else { return nil }
        var lines = stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.last == "" else { return nil }
        lines.removeLast()
        guard let block = statBlock(lines[...]), block.rest.isEmpty else { return nil }
        return block.stat
    }

    /// `rv-box-turns preview`: its `preview`, `turns` and `turn` lines, then
    /// a stat block. Nil for anything else, a missing record included.
    package static func preview(status: Int32, stdout: String) -> BoxTurnPreview? {
        guard status == 0, stdout.utf8.count <= maximumAnswerBytes else { return nil }
        var lines = stdout.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.last == "" else { return nil }
        lines.removeLast()
        guard let first = lines.first, let head = counts(first, tag: "preview", fields: 3), head[0] >= 1,
            head[1] == head[0] - 1, lines.count >= 2, let listed = counts(lines[1], tag: "turns", fields: 2),
            listed[0] == head[1], listed[1] <= listed[0], lines.count >= 2 + listed[1]
        else { return nil }
        var turns: [BoxTurn] = []
        for line in lines[2..<(2 + listed[1])] {
            guard let turn = turn(line, tag: "turn", numbered: true), turn.number == turns.count + 1 else { return nil }
            turns.append(turn)
        }
        guard let block = statBlock(lines[(2 + listed[1])...]), block.rest.isEmpty else { return nil }
        return BoxTurnPreview(turn: head[0], turnsBack: head[1], changedSince: head[2], turns: turns, stat: block.stat)
    }

    /// What a restore, rewind or redo came to, read as untrusted: an
    /// optional `aside <files>` line, then the one line `call`'s verb
    /// prints, naming the same turn. Any other call is not a change.
    package static func change(call: BoxTurnCall, status: Int32, stdout: String, stderr: String) -> BoxTurnChange {
        if status == BoxTurnVerb.notRunningStatus { return .notRunning }
        let unread = BoxTurnChange.failed("the box's answer could not be read; look at the tree before going on")
        if status == BoxTurnVerb.nothingStatus, [.restore, .rewind, .redo].contains(call.verb) { return .nothing }
        guard status == 0 else {
            let said = stderr.split(separator: "\n").last.map(String.init) ?? ""
            return .failed(said.isEmpty ? "the box's turn record answered \(status)" : said)
        }
        var lines = stdout.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)[...]
        guard lines.count <= 2 else { return unread }
        var aside: Int?
        if let first = lines.first, first.hasPrefix("aside\t") {
            guard let count = Int(first.dropFirst("aside\t".count)), count >= 0 else { return unread }
            aside = count
            lines = lines.dropFirst()
        }
        guard lines.count == 1, let line = lines.first else { return unread }
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        switch call.verb {
        case .restore:
            guard fields.count == 3, fields[0] == "restored", let turn = call.turn, fields[1] == turn.word else {
                return unread
            }
            switch fields[2] {
            case "written": return .restored(turn: turn.value, removed: false, setAside: aside)
            case "removed": return .restored(turn: turn.value, removed: true, setAside: aside)
            default: return unread
            }
        case .rewind, .redo:
            let tag = call.verb == .rewind ? "rewound" : "redone"
            guard fields.count == 4, fields[0] == tag, let turns = Int(fields[1]), turns >= 0,
                let files = Int(fields[2]), files >= 0, fields[3].count <= maximumNameLength
            else { return unread }
            if call.verb == .rewind {
                guard let turn = call.turn, turns == turn.value - 1 else { return unread }
            } else {
                guard turns >= 1 else { return unread }
            }
            let names = fields[3].isEmpty ? [] : fields[3].components(separatedBy: ", ")
            guard names.count <= 3, names.count <= files else { return unread }
            return call.verb == .rewind
                ? .rewound(turns: turns, files: files, names: names, setAside: aside)
                : .redone(turns: turns, files: files, names: names, setAside: aside)
        default:
            return .failed("rv asked the box for no change")
        }
    }

    /// `<tag> <count>...` with `fields` non-negative counts, or nil.
    static func counts(_ line: String, tag: String, fields count: Int) -> [Int]? {
        let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == count + 1, fields[0] == tag else { return nil }
        let values = fields.dropFirst().compactMap { field in Int(field).flatMap { $0 >= 0 ? $0 : nil } }
        return values.count == count ? values : nil
    }

    /// A `stat` line and its `file` lines, and the lines after them.
    static func statBlock(_ lines: ArraySlice<String>) -> (stat: BoxTurnStat, rest: ArraySlice<String>)? {
        guard let first = lines.first, let head = counts(first, tag: "stat", fields: 2), head[1] <= head[0],
            lines.count >= 1 + head[1]
        else { return nil }
        let body = lines.dropFirst().prefix(head[1])
        var listed: [BoxTurnFileStat] = []
        for line in body {
            let fields = line.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 4, fields[0] == "file", fields[3].isEmpty == false,
                fields[3].count <= maximumQuotedNameLength, fields[3].contains("\t") == false
            else { return nil }
            let added: Int?
            let removed: Int?
            switch (fields[1], fields[2]) {
            case ("-", "-"):
                added = nil
                removed = nil
            case (let plus, let minus):
                guard let a = Int(plus), a >= 0, let r = Int(minus), r >= 0 else { return nil }
                added = a
                removed = r
            }
            listed.append(BoxTurnFileStat(name: fields[3], added: added, removed: removed))
        }
        return (BoxTurnStat(files: head[0], listed: listed), lines.dropFirst(1 + head[1]))
    }

    /// `<tag> [<n>] <time> <kind> <files> <names>`, tab-separated.
    static func turn(_ line: String, tag: String, numbered: Bool) -> BoxTurn? {
        var fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.first == tag else { return nil }
        fields.removeFirst()
        var number = 1
        if numbered {
            guard let first = fields.first, let value = Int(first), value > 0 else { return nil }
            number = value
            fields.removeFirst()
        }
        guard fields.count == 4, let time = Int64(fields[0]), time >= 0, let files = Int(fields[2]), files >= 0,
            fields[3].count <= maximumNameLength
        else { return nil }
        let kind = BoxTurn.Kind(rawValue: fields[1]) ?? .other
        let names = fields[3].isEmpty ? [] : fields[3].components(separatedBy: ", ")
        return BoxTurn(
            number: number, recordedAt: Date(timeIntervalSince1970: TimeInterval(time)), kind: kind, files: files,
            names: names)
    }
}
