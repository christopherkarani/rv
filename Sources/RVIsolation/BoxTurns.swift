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
