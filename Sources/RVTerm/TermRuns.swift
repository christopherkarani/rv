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
            default:
                guard var line = TermWall.line(event) else { continue }
                if line.owner.isEmpty {
                    let open = facts.values.filter { $0.started <= line.time && ($0.ended ?? .distantFuture) >= line.time }
                    guard open.count == 1, let only = open.first else { continue }
                    line.owner = only.runtime
                }
                wall.add(line)
            }
        }
        trim()
    }

    /// The guest's turns for a running run.
    public mutating func setTurns(runtime: String, turns: [TermTurn]?, current: TermTurnNow?) {
        let key = runtime.lowercased()
        guard facts[key] != nil else { return }
        if let turns { facts[key]?.turns = turns }
        facts[key]?.current = current
    }

    /// Runs, running first, then newest first. `asks` are the requests
    /// waiting; a box's ask names its folder, which ties it to its run.
    public func runs(asks: [TermAsk] = [], now: Date) -> [TermRun] {
        facts.values.map { fact -> TermRun in
            var fact = fact
            let lines = (wall.lines(for: fact.runtime) + (fact.workspace.map { wall.lines(for: $0) } ?? []))
                .sorted { $0.time < $1.time }
            if fact.ended == nil, now.timeIntervalSince(fact.started) > Self.staleAfter {
                fact.ended = max(lines.last?.time ?? fact.started, fact.turns.last?.ended ?? fact.started)
            }
            let mine = fact.ended == nil ? asks.filter { Self.ask($0, belongsTo: fact.project) } : []
            return TermRun(facts: fact, lines: lines, asks: mine)
        }
        .sorted { ($0.isRunning ? 1 : 0, $0.facts.started) > ($1.isRunning ? 1 : 0, $1.facts.started) }
    }

    /// A box's ask says `in <folder>`.
    static func ask(_ ask: TermAsk, belongsTo project: String) -> Bool {
        guard let detail = ask.detail, ask.kind == "Egress" || ask.kind == "Request" else { return false }
        let folder = (project as NSString).lastPathComponent
        return !folder.isEmpty && (detail.hasSuffix("/" + folder) || detail == "in \(folder)" || detail.hasSuffix(project))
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
