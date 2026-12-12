import Foundation

/// Paces what appears on a run so a burst never flashes past. Each new
/// wall line and each finished turn gets a moment of its own, at least
/// `gap` after the one before; it stays hidden until then, shows lit for
/// `lit`, then settles. A turn that ends also sweeps a shimmer across its
/// name for `shimmer`, and until its moment comes the turn still reads as
/// in progress, so a quick turn's spinner is seen. What was already there
/// when rv term first saw a run shows settled, with no motion. Pure.
public struct TermReveal: Equatable, Sendable {
    /// The least time between two things appearing.
    public static let gap: TimeInterval = 0.35
    /// The gap once a burst has queued more than `backlog` seconds ahead.
    static let rushedGap: TimeInterval = 0.12
    static let backlog: TimeInterval = 3
    /// Past this far ahead, the rest of a burst appears together.
    static let queueLimit: TimeInterval = 8
    /// How long a new thing stays lit.
    public static let lit: TimeInterval = 2
    /// How long a finished turn's shimmer takes to cross its name.
    public static let shimmer: TimeInterval = 1.2

    public enum Phase: Equatable, Sendable {
        case hidden
        /// Seconds since it appeared, under `lit`.
        case lit(TimeInterval)
        case settled
    }

    struct Entry: Equatable, Sendable {
        var at: Date
        /// Hidden before `at` (new); a fold that grew stays shown and relights.
        var hides: Bool
        var count: Int
    }

    private var entries: [String: Entry] = [:]
    private var linesPrimed: Set<String> = []
    private var turnsPrimed: Set<String> = []
    private var lastSlot = Date.distantPast

    public init() {}

    // MARK: - Ids

    static func id(_ line: TermWallLine) -> String {
        if let fold = line.foldKey { return "w|\(line.owner)|\(fold)" }
        return "w|\(line.owner)|\(Int(line.time.timeIntervalSinceReferenceDate * 1_000))|\(line.kind.rawValue)|\(line.subject)"
    }

    static func id(_ turn: TermTurn, runtime: String) -> String {
        "t|\(runtime)|\(Int(turn.ended.timeIntervalSinceReferenceDate * 1_000))"
    }

    // MARK: - Seeing what is new

    /// Gives everything new on `runs` its moment. Call whenever the runs
    /// change (new audit rows, a box's answer).
    public mutating func observe(_ runs: [TermRun], now: Date) {
        var seen: Set<String> = []
        for run in runs {
            let runtime = run.facts.runtime
            let primeLines = !linesPrimed.contains(runtime)
            linesPrimed.insert(runtime)
            // A box's turns arrive with its first answer: the ones it
            // already had are history, not news.
            let turnsKnown = run.facts.reachable != nil || !run.facts.turns.isEmpty
            let primeTurns = turnsKnown && !turnsPrimed.contains(runtime)
            if turnsKnown { turnsPrimed.insert(runtime) }
            var items: [(time: Date, id: String, count: Int, prime: Bool)] = run.lines.map {
                ($0.time, Self.id($0), $0.count, primeLines)
            }
            items += run.facts.turns.map { ($0.ended, Self.id($0, runtime: runtime), 1, primeTurns) }
            for item in items.sorted(by: { $0.time < $1.time }) {
                seen.insert(item.id)
                if var entry = entries[item.id] {
                    guard entry.count != item.count else { continue }
                    entry.count = item.count
                    entry.at = slot(now)
                    entry.hides = false
                    entries[item.id] = entry
                } else if item.prime {
                    entries[item.id] = Entry(at: .distantPast, hides: false, count: item.count)
                } else {
                    entries[item.id] = Entry(at: slot(now), hides: true, count: item.count)
                }
            }
        }
        entries = entries.filter { seen.contains($0.key) }
    }

    private mutating func slot(_ now: Date) -> Date {
        let ahead = lastSlot.timeIntervalSince(now)
        let step = ahead > Self.queueLimit ? 0 : ahead > Self.backlog ? Self.rushedGap : Self.gap
        let at = max(now, lastSlot.addingTimeInterval(step))
        lastSlot = at
        return at
    }

    // MARK: - What shows

    func phase(_ id: String, now: Date) -> Phase {
        guard let entry = entries[id] else { return .settled }
        let elapsed = now.timeIntervalSince(entry.at)
        if elapsed < 0 { return entry.hides ? .hidden : .settled }
        return elapsed < Self.lit ? .lit(elapsed) : .settled
    }

    public func phase(of line: TermWallLine, now: Date) -> Phase { phase(Self.id(line), now: now) }

    public func phase(of turn: TermTurn, runtime: String, now: Date) -> Phase {
        phase(Self.id(turn, runtime: runtime), now: now)
    }

    /// Something is still to appear or still lit: keep drawing frames.
    public func moving(now: Date) -> Bool {
        lastSlot.addingTimeInterval(Self.lit) > now
    }

    /// `run` as it shows now: what has not had its moment yet left out,
    /// and a turn still waiting for its moment shown as in progress.
    public func visible(_ run: TermRun, now: Date) -> TermRun {
        guard lastSlot > now else { return run }
        var run = run
        run.lines = run.lines.filter { phase(of: $0, now: now) != .hidden }
        let runtime = run.facts.runtime
        guard let held = run.facts.turns.firstIndex(where: { phase(of: $0, runtime: runtime, now: now) == .hidden })
        else { return run }
        let turn = run.facts.turns[held]
        run.facts.turns = Array(run.facts.turns[..<held])
        if run.isRunning {
            run.facts.current = TermTurnNow(state: .busy, since: turn.began ?? run.facts.turns.last?.ended,
                                            files: turn.files, names: turn.names)
        }
        return run
    }
}
