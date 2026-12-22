import Foundation
import RVDomain
import RVHistory
import RVPacks
import RVPolicy
import RVService

/// The rehearsal against this Mac: the decision log's last seven days, and
/// this binary's own engine (the new version, run from where install.sh
/// downloaded it) answering with no judge, the owner's allow rules and the
/// guard mode as they are now. Nothing is spent, logged or kept.
enum RehearsalLive {
    static let window: TimeInterval = 7 * 24 * 60 * 60

    static func rows(configDirectory: URL, now: Date) -> (rows: [Rehearsal.Row], skipped: Int) {
        let records = DecisionLog(configDirectory: configDirectory).records(since: now.addingTimeInterval(-window), now: now)
        return Rehearsal.rows(records)
    }

    /// Stops (true), runs (false). An indeterminate answer is a refusal,
    /// so it counts as a stop, as the hook treats it.
    /// `exceptions` false sets the owner's allowlist aside, everything
    /// else as it is.
    static func ask(home: HomeDirectory?, now: Date, exceptions: Bool = true) -> Rehearsal.Ask {
        let none: @Sendable (WorkingDirectory?, Date) -> AllowlistSnapshot = { _, _ in .empty }
        let world = LiveEvaluateWorld(
            home: home,
            gated: EvaluationWorld.assemble(home: home, snapshots: nil, catalog: nil).withoutJudge(),
            clock: { now },
            allowlist: exceptions ? nil : none
        )
        return { command, cwd, host in
            let verdict = await world.peekVerdict(
                command: ShellCommand(rawValue: command),
                cwd: cwd.flatMap(WorkingDirectory.init(validating:)),
                host: host
            )
            return stops(verdict)
        }
    }

    /// Whether the new version stops what `verdict` answers. A lean cut
    /// runs once rv keeps its copies, and the log counts one as ran
    /// (`Rehearsal.rows`), so it runs here too; reading its would-be deny
    /// listed every copy-first command as "now stops".
    static func stops(_ verdict: GatedVerdict) -> Bool {
        if case .leanWatched = verdict.disposition { return false }
        switch verdict.shown.decision {
        case .allow: return false
        case .deny, .indeterminate: return true
        }
    }

    /// Core stops: the packs' critical rules and rv's own files. When the
    /// packs can't be read, every rule counts as core: a rehearsal that
    /// can't tell must not let a lost stop pass as a change.
    static func isCore() -> @Sendable (String) -> Bool {
        guard let snapshots = try? PackRegistry.loadAll() else { return { _ in true } }
        var critical: Set<String> = [RVWiringPaths.ruleID.rawValue]
        for snapshot in snapshots {
            for rule in snapshot.destructive where rule.severity == .critical {
                critical.insert(RuleID(pack: snapshot.id, pattern: rule.name).rawValue)
            }
        }
        let core = critical
        return { core.contains($0) }
    }
}
