#if os(macOS)
import Foundation
import RVIsolation

/// rvd puts back projects a dead workspace host left under an rv volume:
/// once at start (a reboot or logout leaves them), then every minute (a
/// host killed outright runs no cleanup of its own).
enum RVDWorkspaceSweep {
    static let interval = 60

    /// Only for the owner's own rvd; a test HOME never sweeps the machine.
    static func start(log: @escaping @Sendable (String) -> Void) {
        log("rvd: watching for stranded rv volumes every \(interval)s")
        schedule(after: 0, previous: WorkspaceSweepReport(), log: log)
    }

    private static func schedule(
        after seconds: Int,
        previous: WorkspaceSweepReport,
        log: @escaping @Sendable (String) -> Void
    ) {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(seconds)) {
            let report = WorkspaceHosts.sweepStranded()
            for line in lines(report, previous: previous) { log(line) }
            schedule(after: interval, previous: report, log: log)
        }
    }

    /// Every restore is logged. A failure is logged with its reason when it
    /// first shows up or its reason changes, and a volume left alone when it
    /// first shows up: not on every sweep.
    static func lines(_ report: WorkspaceSweepReport, previous: WorkspaceSweepReport) -> [String] {
        report.restored.map { "rvd: put \($0) back from a stranded rv volume" }
            + report.failed
                .filter { previous.failed.contains($0) == false || previous.reasons[$0] != report.reasons[$0] }
                .map { project in
                    "rvd: could not put \(project) back"
                        + (report.reasons[project].map { ": " + $0 } ?? " yet")
                        + "; every sweep and rv start tries again"
                }
            + report.inUse.filter { previous.inUse.contains($0) == false }
                .map { "rvd: \($0) is under a stranded rv volume; left mounted while something is still inside it" }
            + report.unclaimed.filter { previous.unclaimed.contains($0) == false }
                .map { "rvd: \($0) is under an rv volume with no record of where the project went; not touched" }
    }
}
#endif
