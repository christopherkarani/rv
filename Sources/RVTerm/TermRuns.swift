import Foundation
import RVHistory

/// Every box run rv term knows of, built from the audit log as it is read:
/// `runtime.session` starts a run (only one in a workspace, which is what
/// the box launches), `runtime.ended` ends it, and wall rows (`TermWall`)
/// add lines. Turns come from the guest through the command.
public struct TermRunLedger: Equatable, Sendable {
    /// Runs kept, newest first.
    public static let runLimit = 40
    /// A run with no end row this long after its start is shown as ended
    /// at its last line (an rvd that died never wrote one).
    public static let staleAfter: TimeInterval = 24 * 3_600

    public private(set) var facts: [String: TermRunFacts] = [:]
    public private(set) var wall = TermWallStore()
    /// What the agents did, per project folder (the holder's record).
    public private(set) var steps: [String: [TermStep]] = [:]
    /// What came home from each project's box (`box-landings.jsonl`).
    public private(set) var landings: [String: [TermLanding]] = [:]
    /// A login-less request refused at rv's proxy, per host, waiting to
    /// see whether a second refusal follows (`signInWindow`).
    private var unanswered: [String: Date] = [:]
    /// git's first request carries no login and its login follows the 407
    /// at once: one refusal alone is that handshake. A second for the same
    /// host this soon after means the login itself was refused.
    static let signInWindow: TimeInterval = 5

    public init() {}

    public mutating func absorb(_ events: [AuditEvent]) {
        for event in events {
            switch event.kind {
            case .runtimeSession:
                guard let runtime = event.runtime?.lowercased(), let workspace = event.workspace,
                    facts[runtime] == nil
                else { continue }
                facts[runtime] = TermRunFacts(
                    runtime: runtime, workspace: workspace, agent: Self.agent(event.detail["host"]),
                    project: TermText.clean(event.subject), wall: Self.wall(event.detail["backend"]),
                    started: event.time)
            case .runtimeEnded:
                guard let runtime = event.runtime?.lowercased(), facts[runtime] != nil else { continue }
                facts[runtime]?.ended = event.time
            case .egressDenied where event.reason == "denied-credential":
                let host = TermText.clean(event.subject)
                if let first = unanswered[host], event.time.timeIntervalSince(first) <= Self.signInWindow,
                   event.time >= first {
                    unanswered[host] = nil
                    wall.add(TermWallLine(owner: (event.runtime ?? event.workspace ?? "").lowercased(), time: event.time,
                                          kind: .net, verdict: .failed, subject: host, note: "couldn't sign in to",
                                          foldKey: "failed:\(host)"))
                } else {
                    unanswered[host] = event.time
                }
            default:
                // A line with no box id (rv's proxy denial log) stays under
                // no box: Stream shows it, no run page claims it.
                guard let line = TermWall.line(event) else { continue }
                wall.add(line)
            }
        }
        trim()
    }

    /// The guest's turns for a running run. `reachable` false means the
    /// box's holder did not answer, so the run is not running any more.
    public mutating func setTurns(runtime: String, turns: [TermTurn]?, current: TermTurnNow?, reachable: Bool? = nil) {
        let key = runtime.lowercased()
        guard facts[key] != nil else { return }
        if let turns { facts[key]?.turns = turns }
        facts[key]?.current = current
        if let reachable { facts[key]?.reachable = reachable }
    }

    /// What came home from boxes, by project folder.
    public mutating func setLandings(_ all: [String: [TermLanding]]) {
        landings = all
    }

    /// The landing of a finished run: the first that came home from its
    /// folder from a little before it ended to ten minutes after.
    static func landing(for fact: TermRunFacts, in all: [TermLanding]) -> TermLanding? {
        guard let ended = fact.ended else { return nil }
        return all.filter { $0.landed >= ended.addingTimeInterval(-30) && $0.landed <= ended.addingTimeInterval(600) }
            .min { $0.landed < $1.landed }
    }

    /// Every step the box in `project` has kept, from all its agents' logs.
    public mutating func setSteps(project: String, steps: [TermStep]) {
        self.steps[project] = steps.sorted { $0.time < $1.time }
    }

    /// A run's own steps: its agent's, from its start to its end (a log
    /// that goes on across runs, such as a resumed session, is split by
    /// time). Steps from a few seconds either side count, for clocks.
    static func steps(for fact: TermRunFacts, in all: [TermStep], now: Date) -> [TermStep] {
        let from = fact.started.addingTimeInterval(-10)
        let to = (fact.ended ?? now).addingTimeInterval(10)
        let agent = fact.agent.lowercased()
        return all.filter { step in
            step.time >= from && step.time <= to && (agent == "agent" || step.agent == agent)
        }
    }

    /// The runs that may still be running: per folder, only the newest
    /// run without an end row (one folder holds one box), younger than
    /// `staleAfter`, and not one of rv's own self-test boxes. These are
    /// the ones worth asking the box about.
    public func candidates(now: Date) -> [TermRunFacts] {
        var newest: [String: TermRunFacts] = [:]
        for fact in facts.values where fact.ended == nil && !Self.isSelfTest(fact)
            && now.timeIntervalSince(fact.started) <= Self.staleAfter {
            if let seen = newest[fact.project], seen.started >= fact.started { continue }
            newest[fact.project] = fact
        }
        return newest.values.sorted { $0.started < $1.started }
    }

    /// rv's own containment tests start boxes with no named agent in a
    /// temporary folder; they are not anyone's run.
    public static func isSelfTest(_ fact: TermRunFacts) -> Bool {
        guard fact.agent == "agent" else { return false }
        return ["/tmp/", "/private/tmp/", "/var/folders/", "/private/var/folders/"].contains { fact.project.hasPrefix($0) }
    }

    /// Runs, running first, then newest first.
    public func runs(now: Date) -> [TermRun] {
        let live = Set(candidates(now: now).filter { $0.reachable != false }.map(\.runtime))
        return facts.values.filter { !Self.isSelfTest($0) }.map { fact -> TermRun in
            var fact = fact
            let lines = (wall.lines(for: fact.runtime) + (fact.workspace.map { wall.lines(for: $0) } ?? []))
                .sorted { $0.time < $1.time }
            if fact.ended == nil, !live.contains(fact.runtime) {
                fact.ended = max(lines.last?.time ?? fact.started, fact.turns.last?.ended ?? fact.started)
                fact.stranded = true
            }
            var run = TermRun(facts: fact, lines: lines)
            run.steps = Self.steps(for: fact, in: steps[fact.project] ?? [], now: now)
            run.landing = Self.landing(for: fact, in: landings[fact.project] ?? [])
            run.asOf = now
            return run
        }
        .sorted { ($0.isRunning ? 1 : 0, $0.facts.started) > ($1.isRunning ? 1 : 0, $1.facts.started) }
    }

    /// `claude`, `codex`, `agy` from a hook host's raw name.
    static func agent(_ host: String?) -> String {
        guard let host = host?.lowercased(), !host.isEmpty else { return "agent" }
        if host.hasPrefix("claude") { return "claude" }
        if host.hasPrefix("codex") { return "codex" }
        if host.hasPrefix("antigravity") || host.hasPrefix("agy") || host.hasPrefix("gemini") { return "agy" }
        if host.hasPrefix("opencode") { return "opencode" }
        return TermText.clean(host)
    }

    static func wall(_ backend: String?) -> String {
        switch backend {
        case "microvm": "micro-VM"
        case "seatbelt", "landlock": "cage"
        default: "box"
        }
    }

    private mutating func trim() {
        guard facts.count > Self.runLimit else { return }
        let keep = facts.values.sorted { $0.started > $1.started }.prefix(Self.runLimit).map(\.runtime)
        facts = facts.filter { keep.contains($0.key) }
    }
}
