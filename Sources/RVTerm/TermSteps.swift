import Foundation
import RVDomain

/// One thing an agent did in the box, from its own session log (the
/// holder keeps the rows on the Mac; `BoxStepsWire` in RVIsolation says
/// what a row may hold). A call and its result are one step: `finished`
/// and `ok` arrive with the result. Pure values.
public struct TermStep: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable, CaseIterable {
        /// What you asked: starts a turn.
        case prompt
        case run
        case read
        case search
        case edit
        case write
        /// Any other tool (a web fetch, a sub-agent, an MCP tool).
        case tool
        /// One line of what the agent said.
        case said
        /// The agent finished its turn.
        case end
    }

    public var time: Date
    public var kind: Kind
    /// A command, a path inside the project, a first line.
    public var subject: String
    /// Pairs a call with its result.
    public var callID: String?
    /// When the result came; nil while it runs (or for kinds with none).
    public var finished: Date?
    public var ok: Bool?
    public var exitCode: Int?
    public var took: TimeInterval?
    public var added: Int?
    public var removed: Int?
    /// claude, codex, pi.
    public var agent: String
    /// A joining agent's seat (`codex-1`); nil for the first agent.
    public var seat: String?

    public init(
        time: Date, kind: Kind, subject: String, callID: String? = nil, finished: Date? = nil, ok: Bool? = nil,
        exitCode: Int? = nil, took: TimeInterval? = nil, added: Int? = nil, removed: Int? = nil, agent: String,
        seat: String? = nil
    ) {
        self.time = time
        self.kind = kind
        self.subject = subject
        self.callID = callID
        self.finished = finished
        self.ok = ok
        self.exitCode = exitCode
        self.took = took
        self.added = added
        self.removed = removed
        self.agent = agent
        self.seat = seat
    }

    /// A command, edit or tool call with no result yet.
    public var isOpen: Bool {
        finished == nil && [.run, .read, .search, .edit, .write, .tool].contains(kind)
    }

    /// Changes a file.
    public var isChange: Bool { kind == .edit || kind == .write }
}

/// One turn read from the steps: what you asked, what the agent did, what
/// it said last, and whether it finished.
public struct TermStepTurn: Equatable, Sendable {
    /// Nil for steps before the first prompt the log holds.
    public var prompt: String?
    public var began: Date
    /// The agent's end of turn; nil while it works (or when the log has no
    /// end row and a newer prompt has not come).
    public var ended: Date?
    /// Calls and edits, oldest first (no prompt, said or end rows).
    public var steps: [TermStep]
    /// The newest thing it said in this turn.
    public var said: String?
    /// `said` is the error the turn ended on (no credit, a bad key).
    public var saidError = false
    public var lastActivity: Date

    /// Commands run.
    public var commands: Int { steps.filter { $0.kind == .run }.count }
    /// Commands that failed.
    public var failed: Int { steps.filter { $0.kind == .run && $0.ok == false }.count }
    /// Distinct files edited or written.
    public var files: Int { Set(steps.filter(\.isChange).map(\.subject)).count }

    /// `3 files · 7 commands`, leaving out what is zero.
    public var summary: String {
        var parts: [String] = []
        if files > 0 { parts.append(files == 1 ? "1 file" : "\(files) files") }
        if commands > 0 {
            parts.append((commands == 1 ? "1 command" : "\(commands) commands") + (failed > 0 ? " (\(failed) failed)" : ""))
        }
        if parts.isEmpty, steps.isEmpty == false { parts.append(steps.count == 1 ? "1 step" : "\(steps.count) steps") }
        return parts.joined(separator: " · ")
    }
}

public enum TermSteps {
    /// Longest subject kept.
    static let subjectLimit = 240

    /// Rows (JSON objects, as the holder kept them) of one log into steps,
    /// each result folded into its call. Paths inside the box's project
    /// tree (`/rv/project/tree/…`, a seat's worktree, or the Mac path the
    /// tree is mounted at) read relative to the project. Rows that do not
    /// read are left out.
    public static func decode(rows: [String], agent: String, seat: String?, project: String) -> [TermStep] {
        var out: [TermStep] = []
        var open: [String: Int] = [:]
        let decoder = JSONDecoder()
        for row in rows {
            guard let object = try? decoder.decode(JSONValue.self, from: Data(row.utf8)), object.asObject != nil,
                let seconds = number(object["t"]), let raw = object["k"]?.string
            else { continue }
            let time = Date(timeIntervalSince1970: seconds)
            let id = object["id"]?.string.map { String($0.prefix(128)) }
            if raw == "done" {
                guard let id, let index = open.removeValue(forKey: id) else { continue }
                // One call can carry several edits (a Codex patch): all finish.
                for at in out.indices where at >= index && out[at].callID == id && out[at].finished == nil {
                    out[at].finished = time
                    out[at].ok = object["ok"]?.bool ?? true
                    out[at].exitCode = integer(object["x"])
                    out[at].took = integer(object["ms"]).map { Double($0) / 1000 } ?? time.timeIntervalSince(out[at].time)
                    if out[at].isChange, let added = integer(object["a"]), let removed = integer(object["r"]),
                        at == index, out.lastIndex(where: { $0.callID == id }) == index
                    {
                        out[at].added = added
                        out[at].removed = removed
                    }
                }
                continue
            }
            guard let kind = TermStep.Kind(rawValue: raw) else { continue }
            var subject = TermText.clean(object["s"]?.string ?? "")
            if [.read, .edit, .write, .search].contains(kind) { subject = relative(subject, project: project, seat: seat) }
            if subject.count > subjectLimit { subject = String(subject.prefix(subjectLimit - 1)) + "…" }
            var step = TermStep(time: time, kind: kind, subject: subject, callID: id, agent: agent, seat: seat)
            if kind == .said, object["ok"]?.bool == false { step.ok = false }
            if kind == .run, let ok = object["ok"]?.bool {
                // A command the person ran themselves (Pi's `!`): its result is in the row.
                step.ok = ok
                step.exitCode = integer(object["x"])
                step.finished = time
            }
            step.added = integer(object["a"])
            step.removed = integer(object["r"])
            if let id, step.isOpen, open[id] == nil { open[id] = out.count }
            out.append(step)
        }
        return out
    }

    /// Steps grouped into turns: each prompt starts one, an end row closes
    /// it. Oldest first.
    public static func turns(_ steps: [TermStep]) -> [TermStepTurn] {
        var out: [TermStepTurn] = []
        for step in steps.sorted(by: { $0.time < $1.time }) {
            switch step.kind {
            case .prompt:
                out.append(TermStepTurn(prompt: step.subject, began: step.time, ended: nil, steps: [], said: nil,
                                        lastActivity: step.time))
                continue
            default:
                break
            }
            if out.isEmpty || out[out.count - 1].ended != nil && step.kind != .said && step.kind != .end {
                // Work with no prompt in the log before it (an older part of
                // the session, or a turn the agent began by itself).
                if out.isEmpty || step.time.timeIntervalSince(out[out.count - 1].ended ?? step.time) > 1 {
                    out.append(TermStepTurn(prompt: nil, began: step.time, ended: nil, steps: [], said: nil,
                                            lastActivity: step.time))
                }
            }
            var turn = out[out.count - 1]
            switch step.kind {
            case .said:
                turn.said = step.subject
                turn.saidError = step.ok == false
            case .end: turn.ended = step.time
            default: turn.steps.append(step)
            }
            turn.lastActivity = max(turn.lastActivity, step.finished ?? step.time)
            out[out.count - 1] = turn
        }
        // A turn a newer prompt followed is over, end row or not.
        for index in out.indices.dropLast() where out[index].ended == nil {
            out[index].ended = out[index].lastActivity
        }
        return out
    }

    /// `/rv/project/tree/src/a.ts` → `src/a.ts`.
    static func relative(_ path: String, project: String, seat: String?) -> String {
        var prefixes = ["/rv/project/tree/"]
        if let seat { prefixes.append("/rv/project/worktrees/\(seat)/") }
        if project.hasPrefix("/") { prefixes.append(project.hasSuffix("/") ? project : project + "/") }
        for prefix in prefixes where path.hasPrefix(prefix) && path.count > prefix.count {
            return String(path.dropFirst(prefix.count))
        }
        return path
    }

    static func number(_ value: JSONValue?) -> Double? {
        guard let double = value?.double, double.isFinite else { return nil }
        return double
    }

    static func integer(_ value: JSONValue?) -> Int? {
        guard let double = number(value), abs(double) < 1e12 else { return nil }
        return Int(double)
    }
}
