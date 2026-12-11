import Foundation
import RVHistory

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

    public init(number: Int, ended: Date, kind: Kind = .turn, files: Int, names: [String]) {
        self.number = number
        self.ended = ended
        self.kind = kind
        self.files = files
        self.names = names
    }

    /// `3 files · clock.ts, clock.spec.ts +1`.
    public var summary: String {
        let count = files == 1 ? "1 file" : "\(files) files"
        guard !names.isEmpty else { return count }
        let more = files > names.count ? " +\(files - names.count)" : ""
        return "\(count) · \(names.map(Self.lastName).joined(separator: ", "))\(more)"
    }

    static func lastName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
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
    /// rv is asking you something for this run.
    case needsYou
    /// The agent runs, and rv cannot tell whether it works or waits.
    case running
    case finished

    public var word: String {
        switch self {
        case .working: "Working"
        case .idle: "Idle"
        case .needsYou: "Needs you"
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
    /// Asks waiting for this run.
    public var asks: [TermAsk]

    public init(facts: TermRunFacts, lines: [TermWallLine] = [], asks: [TermAsk] = []) {
        self.facts = facts
        self.lines = lines
        self.asks = asks
    }

    public var id: String { facts.id }
    public var isRunning: Bool { facts.ended == nil }

    public var status: TermRunStatus {
        if facts.ended != nil { return .finished }
        if !asks.isEmpty { return .needsYou }
        switch facts.current?.state {
        case .busy: return .working
        case .idle: return .idle
        case .unknown, nil: return .running
        }
    }

    /// How long it ran, or has run so far.
    public func duration(now: Date) -> TimeInterval {
        max(0, (facts.ended ?? now).timeIntervalSince(facts.started))
    }

    /// When turn `number` began: the previous turn's end, or the start.
    public func began(_ turn: TermTurn) -> Date {
        facts.turns.last { $0.number < turn.number }?.ended ?? facts.started
    }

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
    public var files: Int { facts.turns.reduce(0) { $0 + $1.files } + (facts.current?.files ?? 0) }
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
