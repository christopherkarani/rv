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
