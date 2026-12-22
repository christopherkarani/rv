import Foundation
import RVHistory
import enum RVDomain.PathText

/// One agent session in the box, as rv term shows it: a run, laid out the
/// way a deploy is (status, clock, turns as steps, one quiet line for each
/// thing that crossed the box wall). Its start and end come from the
/// audit log (`runtime.session`, `runtime.ended`); its turns from the
/// guest, which the command asks (`TermRunLedger.setTurns`). Pure values.
public struct TermRunFacts: Equatable, Sendable {
    /// The runtime session rv started the agent in (audit `runtime`).
    public var runtime: String
    /// The workspace session (audit `workspace`), when known.
    public var workspace: String?
    public var agent: String
    /// The project's folder, as recorded.
    public var project: String
    /// "micro-VM" or "cage".
    public var wall: String
    public var started: Date
    /// Nil while the agent still runs.
    public var ended: Date?
    /// Finished turns, oldest first.
    public var turns: [TermTurn]
    /// The turn in progress, from the guest; nil when it could not be asked.
    public var current: TermTurnNow?
    /// Whether the box's holder answered the last time rv term asked; nil
    /// before it asked (or where it can't ask).
    public var reachable: Bool?
    /// Never wrote an end row, but is no longer running: a newer run took
    /// its folder, its box stopped answering, or it is days old. Its work
    /// may still wait inside the box.
    public var stranded = false

    public init(
        runtime: String, workspace: String? = nil, agent: String, project: String, wall: String, started: Date,
        ended: Date? = nil, turns: [TermTurn] = [], current: TermTurnNow? = nil
    ) {
        self.runtime = runtime.lowercased()
        self.workspace = workspace?.lowercased()
        self.agent = agent
        self.project = project
        self.wall = wall
        self.started = started
        self.ended = ended
        self.turns = turns
        self.current = current
    }

    /// The short id rv term shows ("cc8a1").
    public var id: String { TermRunID.short(runtime) }
}

public enum TermRunID {
    /// The first five letters and digits of a runtime id, lowercased.
    public static func short(_ runtime: String) -> String {
        String(runtime.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(5))
    }
}

/// Every turn, built from the guest's busy/idle marks and its file
/// checkpoints. A turn that changed no files leaves no checkpoint, so
/// the marks are what count turns; a checkpoint gives a turn its files
/// when it was recorded at that turn's end. Without marks (an older
/// image) the checkpoints are the turns, as before.
public enum TermTurns {
    /// How far a checkpoint's time may sit from the idle mark it goes with.
    static let matchWindow: TimeInterval = 5

    public static func merge(checkpoints: [TermTurn], marks: [(busy: Bool, at: Date)]?) -> [TermTurn] {
        guard let marks, marks.contains(where: { !$0.busy }) else { return checkpoints }
        var unused = checkpoints
        var out: [TermTurn] = []
        var began: Date?
        let firstMark = marks.first?.at ?? .distantFuture
        // Checkpoints from before the marks began keep their place.
        let older = unused.filter { $0.ended < firstMark.addingTimeInterval(-matchWindow) }
        unused.removeAll { $0.ended < firstMark.addingTimeInterval(-matchWindow) }
        out += older
        for mark in marks {
            if mark.busy {
                if began == nil { began = mark.at }
                continue
            }
            var turn = TermTurn(number: 0, ended: mark.at, files: 0, names: [], began: began)
            if let index = unused.indices.min(by: { abs(unused[$0].ended.timeIntervalSince(mark.at)) < abs(unused[$1].ended.timeIntervalSince(mark.at)) }),
                abs(unused[index].ended.timeIntervalSince(mark.at)) <= matchWindow {
                let checkpoint = unused.remove(at: index)
                turn.files = checkpoint.files
                turn.names = checkpoint.names
                turn.kind = checkpoint.kind
            } else if began == nil {
                // An idle with no busy before it and no change: nothing to show.
                continue
            }
            out.append(turn)
            began = nil
        }
        out += unused
        out.sort { $0.ended < $1.ended }
        for index in out.indices { out[index].number = index + 1 }
        return out
    }
}

/// One finished turn.
public struct TermTurn: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// An agent turn ended.
        case turn
        /// Where a session began (an agent without turn hooks).
        case start
    }

    /// 1 is the oldest.
    public var number: Int
    public var ended: Date
    public var kind: Kind
    public var files: Int
    /// Up to three changed names.
    public var names: [String]
    /// When the turn began (the guest's busy mark), when known.
    public var began: Date?

    public init(number: Int, ended: Date, kind: Kind = .turn, files: Int, names: [String], began: Date? = nil) {
        self.number = number
        self.ended = ended
        self.kind = kind
        self.files = files
        self.names = names
        self.began = began
    }

    /// `3 files · clock.ts, clock.spec.ts +1`; `no files changed`.
    public var summary: String {
        if files == 0 { return "no files changed" }
        let count = files == 1 ? "1 file" : "\(files) files"
        guard !names.isEmpty else { return count }
        let more = files > names.count ? " +\(files - names.count)" : ""
        return "\(count) · \(names.map(Self.lastName).joined(separator: ", "))\(more)"
    }

    static func lastName(_ path: String) -> String {
        let name = PathText.lastComponent(path)
        return name.isEmpty ? path : name
    }
}

/// The turn in progress, as the guest reports it.
public struct TermTurnNow: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case busy
        case idle
        /// The agent has no prompt hook (Codex, Antigravity) or the box
        /// is on an older image.
        case unknown
    }

    public var state: State
    public var since: Date?
    /// Files changed since the newest finished turn.
    public var files: Int
    public var names: [String]

    public init(state: State, since: Date? = nil, files: Int = 0, names: [String] = []) {
        self.state = state
        self.since = since
        self.files = files
        self.names = names
    }
}

/// What a run is doing, in the words the header shows.
public enum TermRunStatus: Equatable, Sendable {
    /// The agent works on a prompt.
    case working
    /// The agent waits for your next prompt in its window.
    case idle
    /// The agent runs, and rv cannot tell whether it works or waits.
    case running
    case finished

    public var word: String {
        switch self {
        case .working: "Working"
        case .idle: "Idle"
        case .running: "Running"
        case .finished: "Finished"
        }
    }
}

/// A run with its wall lines, ready to draw.
public struct TermRun: Equatable, Sendable {
    public var facts: TermRunFacts
    /// Oldest first.
    public var lines: [TermWallLine]
    /// What its agent did, oldest first (``TermSteps``); empty when the
    /// box kept none (an older rv, or an agent whose log rv can't read).
    public var steps: [TermStep] = []
    /// What came home when it ended (`TermRunLedger.landings`).
    public var landing: TermLanding?

    public init(facts: TermRunFacts, lines: [TermWallLine] = [], steps: [TermStep] = []) {
        self.facts = facts
        self.lines = lines
        self.steps = steps
    }

    /// The steps as turns, each titled by its prompt.
    public var stepTurns: [TermStepTurn] { TermSteps.turns(steps) }

    /// The error its last turn ended on, from the agent's log (the model
    /// had no credit, a key was refused); nil when it ended well.
    public var endedOnError: String? {
        guard let turn = stepTurns.last, turn.saidError else { return nil }
        return turn.said
    }

    /// The command or edit the agent is on now, while it runs.
    public var currentStep: TermStep? {
        guard isRunning else { return nil }
        return steps.last { $0.isOpen && $0.kind != .read && $0.kind != .search }
    }

    /// The number of the turn the agent is on, or would start next: the step
    /// turns' count when the agent's log was read, else the box's own marks.
    public var turnNumber: Int {
        let turns = stepTurns
        if !turns.isEmpty { return turns.count }
        // The box numbers turns across every run it held; this run counts
        // its own, so a new run starts at turn 1.
        return ownTurns.count + 1
    }

    /// Commands, failed commands and changed files over the run's steps.
    public var stepTotals: (commands: Int, failed: Int, files: Int) {
        let runs = steps.filter { $0.kind == .run }
        // An edit through the shell (`echo >> README.md`) is no edit step:
        // the box's own count of changed files covers it.
        let edited = Set(steps.filter(\.isChange).map(\.subject)).count
        return (runs.count, runs.filter { $0.ok == false }.count, max(edited, files))
    }

    /// Working while the newest prompt's turn is open and the agent did
    /// something in the last 15 minutes; waiting once its turn ended.
    private var stepStatus: TermRunStatus? {
        guard let turn = stepTurns.last else { return nil }
        guard turn.ended == nil else { return .idle }
        guard let now = asOf else { return .working }
        return now.timeIntervalSince(turn.lastActivity) >= Self.quietAfter ? .idle : .working
    }

    public var id: String { facts.id }
    public var isRunning: Bool { facts.ended == nil }

    public var status: TermRunStatus {
        if facts.ended != nil { return .finished }
        switch facts.current?.state {
        case .busy: return quietTooLong ? .idle : .working
        case .idle: return .idle
        case .unknown, nil: return stepStatus ?? .running
        }
    }

    /// A busy turn this quiet is taken as over: no file changed and
    /// nothing crossed the wall for this long. An older agent image never
    /// marks idle after a turn that changed nothing, so its box would say
    /// "working" for hours.
    public static let quietAfter: TimeInterval = 15 * 60

    /// When the status was read; set by the ledger from its clock.
    var asOf: Date?

    var quietTooLong: Bool {
        guard let now = asOf, let current = facts.current, current.state == .busy, current.files == 0 else { return false }
        let since = current.since ?? facts.started
        let last = max(since, lines.last?.time ?? since)
        return now.timeIntervalSince(last) >= Self.quietAfter
    }

    /// How long it ran, or has run so far.
    /// From start to end, widened to hold its own steps: the box's clock
    /// can put a turn a few seconds outside the run's events, and the
    /// header must never read shorter than a turn under it.
    public func duration(now: Date) -> TimeInterval {
        let turns = stepTurns
        let start = min(facts.started, turns.first?.began ?? facts.started)
        var end = facts.ended ?? now
        if facts.ended != nil, let last = turns.last { end = max(end, last.ended ?? last.lastActivity) }
        return max(0, end.timeIntervalSince(start))
    }

    /// When turn `number` began: the previous turn's end, or the start.
    public func began(_ turn: TermTurn) -> Date {
        if let began = turn.began { return began }
        return facts.turns.last { $0.number < turn.number }?.ended ?? facts.started
    }

    /// Turns that ended before this run started: the box keeps its turns
    /// across runs, so an earlier run's turns come back with it.
    public var earlierTurns: [TermTurn] { facts.turns.filter { $0.ended < facts.started } }

    /// This run's own turns.
    public var ownTurns: [TermTurn] { facts.turns.filter { $0.ended >= facts.started } }

    /// The lines that happened during `turn`.
    public func lines(in turn: TermTurn) -> [TermWallLine] {
        let from = began(turn)
        return lines.filter { $0.time > from && $0.time <= turn.ended }
    }

    /// Lines after the newest finished turn: the turn in progress.
    public var currentLines: [TermWallLine] {
        let from = facts.turns.last?.ended ?? facts.started
        return lines.filter { $0.time > from }
    }

    /// Changed files over the run: finished turns plus the one in progress.
    /// This run's own files: turns from earlier runs in the box are not counted.
    public var files: Int {
        // What came home is the count once the run landed; while it runs,
        // the box's marks (a turn's files and the one in progress can name
        // the same file twice, so never more than both together).
        if let landing { return landing.files }
        return ownTurns.reduce(0) { $0 + $1.files } + (facts.current?.files ?? 0)
    }
    public var stops: Int { lines.filter { $0.verdict == .stopped }.count }
    public var sites: Int { Set(lines.filter { $0.kind == .net }.map(\.subject)).count }
    public var keys: Int { Set(lines.filter { $0.kind == .key }.map(\.subject)).count }

    /// `9 files · 6 sites · 2 keys`, leaving out what is zero.
    public var totals: String {
        var parts = [files == 1 ? "1 file" : "\(files) files"]
        if sites > 0 { parts.append(sites == 1 ? "1 site" : "\(sites) sites") }
        if keys > 0 { parts.append(keys == 1 ? "1 key" : "\(keys) keys") }
        if stops > 0 { parts.append("\(stops) stopped") }
        return parts.joined(separator: " · ")
    }
}

/// One box landing as rv term needs it: when, and how much came home.
public struct TermLanding: Equatable, Sendable {
    public var landed: Date
    public var files: Int
    public var added: Int
    public var removed: Int

    public init(landed: Date, files: Int, added: Int, removed: Int) {
        self.landed = landed
        self.files = files
        self.added = added
        self.removed = removed
    }
}
