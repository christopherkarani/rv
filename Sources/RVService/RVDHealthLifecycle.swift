import Foundation
import RVDomain
import RVIPC
import Synchronization

/// The health record of one supervised rvd run (`RVDHealthLog`).
struct RVDHealthStart: Sendable {
    let log: RVDHealthLog
    let startedAt: ContinuousClock.Instant
}

extension RVDLifecycle {
    /// Writes this run's `start` line, with how the previous run ended.
    /// Only a supervised rvd keeps the record (as with `StartupBackoff`):
    /// one run by hand, by a test or by the SDK writes nothing.
    static func recordStart(
        environment: [String: String],
        now: Date = Date()
    ) -> RVDHealthStart? {
        guard StartupBackoff.isSupervised(environment: environment),
            let home = RVDLaunch.validatedHome(environment: environment)
        else { return nil }
        let log = RVDHealthLog.live(home: home)
        let started = ContinuousClock.now
        let previous = RVDHealthSummary.previousRun(log.read(), currentPID: getpid())
        var gone: Int?
        if previous == .unclean, let alive = log.lastAlive() {
            gone = max(0, Int(now.timeIntervalSince(alive)))
        }
        log.append(RVDHealthEvent(
            at: now, event: .start, version: ProductVersion.semver, previous: previous, goneSeconds: gone))
        return RVDHealthStart(log: log, startedAt: started)
    }

    /// Once rvd serves: the `serving` line, then the stall guard. The guard
    /// pings the runtime the way a hook's Hello does, and on a hang or a
    /// stuck drain shuts rvd down through `exit` (which its supervisor
    /// follows with a fresh start).
    static func startHealth(
        _ health: RVDHealthStart?,
        runtime: ServiceRuntime,
        watchdog: IdleWatchdog,
        exit: @escaping @Sendable () -> Void
    ) {
        guard let health else { return }
        health.log.append(RVDHealthEvent(
            event: .serving, ms: RVDCallStats.milliseconds(ContinuousClock.now - health.startedAt)))
        health.log.touchAlive()
        let hello = Hello(protocolName: ProtocolVersion.name, clientSemver: ProtocolVersion.serviceSemver)
        let guardian = RVDStallGuard(
            log: health.log,
            ping: { _ = await runtime.acknowledge(hello) },
            isDraining: { watchdog.isDraining },
            exit: { _ in
                markOrderlyExit()
                exit()
            })
        stallGuard.keep(guardian)
        guardian.start()
    }

    /// An exit rvd chose (upgrade drain, idle, hang, stuck drain) is not a
    /// crash: it must not count toward the startup crash-loop wait, which
    /// holds every hook call for up to five minutes. A supervised rvd only.
    static func markOrderlyExit() {
        let environment = ProcessInfo.processInfo.environment
        guard StartupBackoff.isSupervised(environment: environment),
            let home = RVDLaunch.validatedHome(environment: environment)
        else { return }
        StartupBackoffStore.live(home: home).save(.survived)
    }

    /// Keeps the guard alive for the process lifetime.
    private static let stallGuard = StallGuardSlot()
}

private final class StallGuardSlot: Sendable {
    private let slot = Mutex<RVDStallGuard?>(nil)

    func keep(_ guardian: RVDStallGuard) {
        slot.withLock { $0 = guardian }
    }
}
