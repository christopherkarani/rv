#if os(macOS)
import Darwin
import Foundation
import RVDomain
import Synchronization

struct ToolOutput {
    var status: Int32
    var stdout: String
    var stderr: String
    var timedOut = false
    var helperStillAlive = false

    init(
        status: Int32,
        stdout: String,
        stderr: String,
        timedOut: Bool = false,
        helperStillAlive: Bool = false
    ) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
        self.helperStillAlive = helperStillAlive
    }
}

enum DiskImageAttempt {
    case done(ToolOutput)
    case yielded
}

/// One diskimage helper at a time. Parallel `hdiutil`/`mount_hfs` calls
/// pile onto diskimagesd until it stops answering; each waiter then sits
/// through its deadline and the F-M shard hits the job cap. The lock is
/// only around the helper, not the contained command.
///
/// A cancelled teardown does not sit out that wait. Non-urgent holders
/// abort when a cancelled caller is queued. The lock stays held until
/// the aborted helper has exited and a preempted attach or mount has
/// been detached or unmounted, so the next helper cannot start on top
/// of a parked process or a leaked device. Lock-wait time counts toward
/// the caller's deadline. The cancelled detach path's own deadlines stay
/// inside the 8-second return bound (`DiskImageCancelBudget`).
enum DiskImageToolSerialization {
    static let lock = Mutex<UInt8>(0)
    private static let priority = Mutex<DiskImagePriority>(DiskImagePriority())

    static func contains(_ path: String) -> Bool {
        path == "/usr/bin/hdiutil" || path == "/sbin/mount_hfs" || path == "/sbin/umount"
    }

    static func notePriorityWaiter() {
        priority.withLock { $0.waiters += 1 }
    }

    static func endPriorityWaiter() {
        priority.withLock { state in
            if state.waiters > 0 { state.waiters -= 1 }
        }
    }

    static func beginHolding(urgent: Bool) {
        priority.withLock { $0.urgent = urgent }
    }

    static func endHolding() {
        priority.withLock { $0.urgent = false }
    }

    /// True when another cancelled teardown is queued. Urgent holders yield
    /// too, unless this acquire was granted a turn (`yieldsToWaiter`).
    /// Otherwise a second `detachCancelledVolume` gives up while the first
    /// still holds the lock and leaves its volume mounted.
    static func hasPriorityWaiter() -> Bool {
        waiterCount() > 0
    }

    static func waiterCount() -> Int {
        priority.withLock { $0.waiters }
    }

    private static let hold = Mutex<DiskHold>(.clear)

    static func publicationGateHeld() -> Bool {
        hold.withLock { $0 != .clear }
    }

    static func note(_ cleanup: PreemptCleanupOutcome, of plan: PreemptedDiskHelperCleanup, pid: pid_t) {
        hold.withLock { hold in
            hold = hold.noting(
                cleanup,
                path: plan.publishedPath,
                pid: pid,
                running: runningHelpers(among: hold.helpers)
            )
        }
    }

    /// One bounded recheck once every helper is dead. The 0.5s sleep, the
    /// 0.25s info, and the stat are clipped to the cancel clock, including
    /// the shared clock `Flag.cancel()` armed while this acquire's deadline
    /// is still nil. A stat that starts with time left stops when that
    /// clock is due, so it does not return past `returnBound`. A zero info
    /// budget returns before `hdiutil info` and before the stat. This does
    /// not spin until the 30-minute cap. `ParkedPath.mayClear` decides.
    static func clearPublicationGateIfDiskIsGone(clock: DiskImageCancelClock) {
        guard case .held(let parkedPath, let helpers) = hold.withLock({ $0 }),
            runningHelpers(among: helpers).isEmpty
        else { return }
        // A parked unmount or detach publishes nothing once it is dead.
        guard let path = parkedPath else { return clearHold(waitingFor: nil) }
        func allowance(_ budget: TimeInterval) -> TimeInterval {
            diskImageRecheckAllowance(
                budget: budget,
                cancelDeadline: diskImageRecheckStatDeadline(
                    local: clock.deadline,
                    shared: CooperativeLaunchStop.cancelClock?.deadline
                ),
                now: Date()
            )
        }
        let wait = allowance(DiskImageCancelBudget.preemptCleanup)
        if wait > 0 {
            usleep(UInt32(wait * 1_000_000))
        }
        let infoBudget = allowance(DiskImageCancelBudget.preemptReap)
        guard infoBudget > 0 else { return }
        let listing = workspaceImageListing(
            path, returnDeadline: Date().addingTimeInterval(infoBudget), clock: clock
        )
        guard let gone = diskImageStatObservingCancelClock(
            localDeadline: clock.deadline,
            sharedDeadline: CooperativeLaunchStop.cancelClock?.deadline,
            stat: { ParkedPath.isProvenGone(path) }
        ) else { return }
        let waited = wait >= DiskImageCancelBudget.preemptCleanup
        guard ParkedPath(path, provenGone: gone).mayClear(listing, waited: waited) else { return }
        clearHold(waitingFor: path)
    }

    /// Clears the hold only if it still waits for `path` and its helpers are
    /// still dead.
    private static func clearHold(waitingFor path: String?) {
        hold.withLock { hold in
            guard case .held(let current, let helpers) = hold,
                runningHelpers(among: helpers).isEmpty
            else { return }
            switch (current, path) {
            case (nil, nil): hold = .clear
            case let (current?, path?) where diskImageSamePath(current, path): hold = .clear
            case (_, _): return
            }
        }
    }
}

final class DiskImageArmedSlice: @unchecked Sendable {
    var deadline: Date?
}

private struct DiskImagePriority: Sendable {
    var waiters = 0
    var urgent = false
}

private func diskDevice(in text: String) -> String? {
    text.split(whereSeparator: \.isWhitespace).map(String.init).first { $0.hasPrefix("/dev/disk") }
}

/// The mountable HFS slice from a `-nomount` attach plist: the entity
/// whose content hint is Apple_HFS, or the sole partition when hints are
/// absent (images rv creates carry exactly one volume).
func hfsSliceDevice(inPlist stdout: String) -> String? {
    guard let entities = systemEntities(inPlist: stdout) else { return nil }
    let devices: [(device: String, hint: String?)] = entities.compactMap { entity in
        guard let device = entity["dev-entry"]?.string else { return nil }
        return (device, entity["content-hint"]?.string)
    }
    if let hfs = devices.first(where: { $0.hint == "Apple_HFS" }) {
        return hfs.device
    }
    let partitions = devices.dropFirst().map(\.device)
    return partitions.count == 1 ? partitions.first : nil
}
#endif
