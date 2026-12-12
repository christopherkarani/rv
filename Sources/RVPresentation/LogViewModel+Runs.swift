import Foundation
import RVDomain

/// One line of `rv log`'s runs table: one agent session and what rv
/// stopped in it. Only what the logs hold: rv records stops and
/// would-stops, not a run's length or the files it changed, so neither
/// is shown.
public struct LogRunSummary: Equatable, Sendable {
    /// The session id, whole.
    public var session: String
    /// The shortest prefix (5 or more characters) no other run in the
    /// window shares: what `rv log <run>` takes.
    public var shortID: String
    public var agent: String
    /// The run's newest row.
    public var newest: Date
    /// `2m`, `3h`, `1d` since the newest row.
    public var age: String
    public var stopped: Int
    public var wouldStop: Int
    /// `★ first save …` when the first save is one of its stops.
    public var firstSave: String?

    public init(
        session: String, shortID: String, agent: String, newest: Date, age: String,
        stopped: Int = 0, wouldStop: Int = 0, firstSave: String? = nil
    ) {
        self.session = session
        self.shortID = shortID
        self.agent = agent
        self.newest = newest
        self.age = age
        self.stopped = stopped
        self.wouldStop = wouldStop
        self.firstSave = firstSave
    }
}

/// Which run `rv log <run>` named.
public enum LogRunMatch: Equatable, Sendable {
    /// Exactly one run: its whole session id, its short id and its agent.
    case one(session: String, shortID: String, agent: String)
    /// No run in the window starts with it.
    case none
    /// More than one does: their short ids, newest first. Never a guess.
    case several([String])
}

extension LogViewModel {
    /// Characters a short run id keeps at least.
    static let shortIDMinimum = 5

    /// Each session in `entries` with its shortest unique prefix (at least
    /// `shortIDMinimum` characters, compared without case).
    static func shortIDs(_ entries: [LogEntry]) -> [String: String] {
        let sessions = Array(Set(entries.compactMap { $0.session.flatMap { $0.isEmpty ? nil : $0 } }))
        var ids: [String: String] = [:]
        for session in sessions {
            let lower = session.lowercased()
            let others = sessions.filter { $0 != session }.map { $0.lowercased() }
            var length = min(shortIDMinimum, session.count)
            while length < session.count, others.contains(where: { $0.hasPrefix(String(lower.prefix(length))) }) {
                length += 1
            }
            ids[session] = String(session.prefix(length))
        }
        return ids
    }

    /// The run `wanted` names among the window's runs: a whole id first,
    /// then a prefix, any case. Two runs under one prefix name neither.
    static func match(_ wanted: String, in newestFirst: [LogEntry], shortIDs: [String: String]) -> LogRunMatch {
        let key = wanted.lowercased()
        var order: [String] = []
        var agents: [String: String] = [:]
        for entry in newestFirst {
            guard let session = entry.session, session.isEmpty == false, agents[session] == nil else { continue }
            order.append(session)
            agents[session] = entry.agent
        }
        guard key.isEmpty == false else { return .none }
        let exact = order.filter { $0.lowercased() == key }
        let found = exact.count == 1 ? exact : order.filter { $0.lowercased().hasPrefix(key) }
        switch found.count {
        case 0: return .none
        case 1:
            let session = found[0]
            return .one(session: session, shortID: shortIDs[session] ?? session, agent: agents[session] ?? "")
        default: return .several(found.map { shortIDs[$0] ?? $0 })
        }
    }

    /// Newest-first entries folded into runs, in the order of each run's
    /// newest row. Rows with no session are not a run. A judge note that
    /// `folds` away still lists its run, with no count of its own: a run
    /// with nothing else reads `–`.
    static func runSummaries(
        _ newestFirst: [LogEntry], folds: Bool, shortIDs: [String: String], now: Date, firstSave: LogFirstSave?
    ) -> [LogRunSummary] {
        var order: [String] = []
        var runs: [String: LogRunSummary] = [:]
        for entry in newestFirst {
            guard let session = entry.session, session.isEmpty == false else { continue }
            var run = runs[session] ?? LogRunSummary(
                session: session, shortID: shortIDs[session] ?? session, agent: entry.agent,
                newest: entry.time, age: StatusViewModel.age(from: entry.time, to: now)
            )
            if runs[session] == nil { order.append(session) }
            if folds, entry.isShadowJudgeNote {
                // Counted in the summary line's judge notes instead.
            } else if entry.stopped {
                run.stopped += 1
            } else {
                run.wouldStop += 1
            }
            if let firstSave, entry.stopped, entry.id == firstSave.id { run.firstSave = firstSave.text }
            runs[session] = run
        }
        return order.compactMap { runs[$0] }
    }

    /// `3 runs on this Mac, last 7 days`; rows with no run are counted
    /// too (`1 run and 2 rows with no run …`, `2 rows …`).
    public var runsHeadline: String {
        func count(_ n: Int, _ word: String) -> String { "\(n) \(word)\(n == 1 ? "" : "s")" }
        let what: String
        switch (runCount, looseCount) {
        case (0, let rows): what = count(rows, "row")
        case (let runs, 0): what = count(runs, "run")
        case (let runs, let rows): what = count(runs, "run") + " and " + count(rows, "row") + " with no run"
        }
        return what + " on this Mac, " + spanLabel
    }

    /// The run's short id, as a word to type after `rv log`.
    public static func runWord(_ shortID: String) -> String {
        shellWord(shortID)
    }
}
