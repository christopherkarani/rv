import RVDomain
import RVPolicy
import RVPresentation
import RVService

/// Packs that are off and would stop an explained command (G2).
///
/// `rv explain` evaluates only the packs in force, so a command the Redis
/// pack would stop read as a plain allow. When the verdict lets the
/// command run, this tries each bundled pack that is off, alone beside the
/// day-one packs, and lists the ones that would stop it with the command
/// that turns each on. Read-only: it never changes the verdict.
enum ExplainOffPacks {
    static func hits(result: EvaluationResult, command: ShellCommand, home: HomeDirectory?) -> [ExplainOffPack] {
        // The owner's custom packs that are off count too (G5).
        guard result.decision == .allow, let probe = try? PackProbe.current(home: home) else { return [] }
        let enabled = EvaluationWorld.walkedPackIDs(home: home).ids
        return rows(probe.offPacksThatWouldStop(command, enabled: enabled), home: home)
    }

    /// Pure core: one row per hit, with the command that turns its pack on.
    static func rows(_ hits: [OffPackHit], home: HomeDirectory? = nil) -> [ExplainOffPack] {
        hits.map { hit in
            ExplainOffPack(packID: hit.packID, ruleID: hit.ruleID, turnOn: turnOnCommand(hit.packID, home: home))
        }
    }

    /// `rv protect redis`
    static func turnOnCommand(_ packID: PackID, home: HomeDirectory? = nil) -> String {
        ProtectTurnOn.command(packID, home: home)
    }
}
