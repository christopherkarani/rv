import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPacks
import RVPolicy

/// What a tool's packs would have stopped had they been on for the last
/// seven days (Chris, 22 Dec 2026, choice 3): the commands agents ran on
/// this Mac, asked again of this binary's own engine with those packs
/// added. No judge, nothing spent, logged or changed.
public struct PackWeekCheck: Equatable, Sendable {
    /// One command a pack would have stopped.
    public struct Find: Equatable, Sendable {
        public var command: String
        public var rule: RuleID
        /// The latest agent that ran it, and when.
        public var host: LedgerHost
        public var time: Date
        /// How often it ran in the week.
        public var times: Int
    }

    /// Newest first.
    public var finds: [Find]
    /// False when the time ran out before every command was asked again:
    /// the finds are real, "nothing else" is not known.
    public var isComplete: Bool
    /// Commands the week holds at all: with none, "nothing" says nothing.
    public var asked: Int

    /// Runs that would have been stops, by the packs that stop them.
    public func count(in packs: [PackID]) -> Int {
        finds.filter { packs.contains($0.rule.pack) }.reduce(0) { $0 + $1.times }
    }

    /// Asks the week again with `packs` on. At most `limit` seconds and
    /// `mostCommands` distinct commands, newest first; only commands that
    /// name something the packs know are asked (the engine skips the rest).
    public static func run(
        home: HomeDirectory, packs: [PackID], now: Date = Date(), limit: TimeInterval = 4, mostCommands: Int = 600
    ) async -> PackWeekCheck {
        let directory = RVPolicyPaths.configDirectory(home: home)
        guard packs.isEmpty == false, DecisionLog.isEnabled(inConfigDirectory: directory),
              let documents = try? PackLibraries.current(home: home).allDocuments(builtIn: PackRegistry.loadAllDocuments())
        else { return PackWeekCheck(finds: [], isComplete: true, asked: 0) }
        let keywords = documents.filter { packs.contains($0.id) }.flatMap(\.keywords)
        let records = DecisionLog(configDirectory: directory).records(since: now.addingTimeInterval(-PackWeek.window), now: now)
        let runs = Self.runs(records) { command in
            let view = Normalize.matchingView(of: ShellCommand(rawValue: command)).rawValue
            return keywords.contains { QuickReject.keywordHits($0, in: view) }
        }
        guard runs.isEmpty == false else { return PackWeekCheck(finds: [], isComplete: true, asked: records.count) }
        let on = EvaluationWorld.walkedPackIDs(home: home).ids
        let world = LiveEvaluateWorld(
            home: home,
            gated: GatedEvaluate(lazySession: {
                EvaluationWorld.makeSession(
                    coverage: PackCoverage.unioningDayOne(WalkedPackIDs(ids: on + packs.filter { on.contains($0) == false })),
                    snapshots: nil, home: home)
            }).withoutJudge(),
            clock: { now })
        let deadline = Date().addingTimeInterval(limit)
        var finds: [Find] = []
        var isComplete = runs.count <= mostCommands
        for run in runs.prefix(mostCommands) {
            guard Date() < deadline else {
                isComplete = false
                break
            }
            let cwd = run.cwd.map { $0 == "~" || $0.hasPrefix("~/") ? home.rawValue + $0.dropFirst() : $0 }
            let verdict = await world.peekVerdict(
                command: ShellCommand(rawValue: run.command), cwd: cwd.flatMap(WorkingDirectory.init(validating:)),
                host: run.host, adding: packs)
            // A lean cut runs with the pack on, too.
            if case .leanWatched = verdict.disposition { continue }
            guard case .deny(let deny) = verdict.shown.decision else { continue }
            let rule = PackWeek.packRule(deny.ruleID, command: run.command)
            guard packs.contains(rule.pack) else { continue }
            finds.append(Find(command: run.command, rule: rule, host: run.host, time: run.time, times: run.times))
        }
        return PackWeekCheck(finds: finds, isComplete: isComplete, asked: records.count)
    }

    /// A distinct command that ran, with its latest agent and folder.
    struct Run: Equatable {
        var command: String
        var cwd: String?
        var host: LedgerHost
        var time: Date
        var times: Int
    }

    /// The log's distinct commands that ran, newest first. Left out: what
    /// was stopped or would have been anyway, rv's own proof calls, and
    /// commands the log cut short or redacted.
    static func runs(_ records: [DecisionRecord], naming isNamed: (String) -> Bool) -> [Run] {
        var found: [String: Run] = [:]
        var named: [String: Bool] = [:]
        for record in records {
            guard record.verdict == .allowed, record.tag == nil,
                  record.wouldBe.map(\.isLeanCut) ?? true,
                  let command = record.command, command.isEmpty == false,
                  command.hasSuffix("…") == false, command.contains("‹") == false
            else { continue }
            let known = named[command] ?? isNamed(command)
            named[command] = known
            guard known else { continue }
            let times = (found[command]?.times ?? 0) + 1
            if let last = found[command], last.time > record.time {
                found[command]?.times = times
            } else {
                found[command] = Run(command: command, cwd: record.cwd, host: record.host, time: record.time, times: times)
            }
        }
        return found.values.sorted { ($0.time, $0.command) > ($1.time, $1.command) }
    }
}
