#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// The sums these tests prove about the budget's constants. Production
/// reads the constants, not these.
extension DiskImageCancelBudget {
    /// Wall time from cancel through the leader reap, the session-death
    /// poll, and a detach that uses only the remainder. Stacking a fresh
    /// `cancelledSequenceBudget` after those waits is not under `returnBound`.
    fileprivate static func wholeSequenceWallTime(reap: TimeInterval, sessionWait: TimeInterval) -> TimeInterval {
        let spent = max(0, reap) + max(0, sessionWait)
        return spent + sequenceRemaining(spentSinceCancel: spent)
    }

    fileprivate static func wholeSequenceStaysUnderReturnBound(
        reap: TimeInterval,
        sessionWait: TimeInterval
    ) -> Bool {
        wholeSequenceWallTime(reap: reap, sessionWait: sessionWait) < returnBound
    }

    /// Wall time when `copySeconds` is clipped to `copyBudget` and detach
    /// then uses the reserved remainder. A copy longer than the clock does
    /// not push the return to `returnBound`.
    fileprivate static func cancelReturnWithClippedCopy(
        copySeconds: TimeInterval,
        timeLeft: TimeInterval
    ) -> TimeInterval {
        let budget = copyBudget(timeLeft: timeLeft) ?? 0
        let ran = min(max(0, copySeconds), budget)
        let afterCopy = max(0, timeLeft - ran)
        return ran + min(detachCap, afterCopy)
    }

    /// Detach still has a positive slice after a copy that used `budget`.
    fileprivate static func detachStillFits(afterCopy budget: TimeInterval, timeLeft: TimeInterval) -> Bool {
        let after = max(0, timeLeft) - max(0, budget)
        return after > 0
    }

    /// True when a waiter whose peer has already held the lock for
    /// `peerHold` still has both cancelled umount slices left. The
    /// accounted peer is force plus one signal grace. A multi-second
    /// force hold is not.
    fileprivate static func waiterCanUnmount(peerHold: TimeInterval) -> Bool {
        let helpers = cancelledDetachHelpers()
        let need = helpers.plainUnmount + helpers.forceUnmount
        return sequenceRemaining(spentSinceCancel: peerHold) >= need
    }

    /// True when the cancelled detach helpers, one preempt reap, and one
    /// preempt cleanup fit in the existing return bound without raising
    /// the detach cap.
    fileprivate static func withinReturnBound(_ helpers: Helpers = cancelledDetachHelpers()) -> Bool {
        let sum = helpers.plainUnmount
            + helpers.forceUnmount
            + helpers.detach
            + preemptReap
            + preemptCleanup
        return sum < returnBound
            && helpers.detach <= detachCap
            && helpers.plainUnmount > 0
            && helpers.forceUnmount > 0
            && helpers.plainUnmount + helpers.forceUnmount <= unmountWindow
    }
}

private func publicationStatMayRun(cancelDeadline: Date?, now: Date) -> Bool {
    diskImageRecheckStatBudget(cancelDeadline: cancelDeadline, now: now) != .skip
}

/// Locked counter plus a release gate, so a parked test worker
/// blocks on a semaphore instead of busy-spinning `stat("/")` while
/// the waiter observes the clock stop.
private final class StatCallCount: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    private let released = DispatchSemaphore(value: 0)

    var value: Int {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }

    func release() {
        value = 1
        released.signal()
    }

    func waitForRelease() {
        released.wait()
    }
}

private final class DeadlineGate: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Date?
    var date: Date? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            stored = newValue
            lock.unlock()
        }
    }
}

/// Cancelled diskimage teardown stays inside the existing 8-second return
/// bound, and a preempted helper does not drop the serialization lock
/// while it, or the attach/mount it published, is still live.
// Serialized: several tests assert wall-clock bounds against shared
// clocks and thread state, which parallel suites on one runner skew.
@Suite("DiskImageCancellation", .serialized)
struct DiskImageCancellationTests {
    @Test func cancelledDetachBudgetStaysInsideEightSeconds() {
        let helpers = DiskImageCancelBudget.cancelledDetachHelpers()
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        #expect(helpers.detach == 5)
        #expect(helpers.detach <= DiskImageCancelBudget.detachCap)
        #expect(helpers.plainUnmount > 0)
        #expect(helpers.forceUnmount > 0)
        #expect(DiskImageCancelBudget.withinReturnBound(helpers))
        let sum = helpers.plainUnmount
            + helpers.forceUnmount
            + helpers.detach
            + DiskImageCancelBudget.preemptReap
            + DiskImageCancelBudget.preemptCleanup
        #expect(sum < DiskImageCancelBudget.returnBound)
        #expect(sum < 8)
    }

    @Test func cancelledUnmountAndDetachUseTheShortCaps() {
        let helpers = DiskImageCancelBudget.cancelledDetachHelpers()
        let plain = DiskImageCancelBudget.urgentDeadline(
            arguments: ["/sbin/umount", "/tmp/rv-workspace"]
        )
        let force = DiskImageCancelBudget.urgentDeadline(
            arguments: ["/sbin/umount", "-f", "/tmp/rv-workspace"]
        )
        let detach = DiskImageCancelBudget.urgentDeadline(
            arguments: ["/usr/bin/hdiutil", "detach", "-force", "-quiet", "/dev/disk3"]
        )
        #expect(plain == helpers.plainUnmount)
        #expect(force == helpers.forceUnmount)
        #expect(detach == helpers.detach)
        #expect(detach == 5)
        #expect(DiskImageCancelBudget.urgentDeadline(
            arguments: ["/usr/bin/hdiutil", "create", "-quiet", "/tmp/rv-inode-t.sparseimage"]
        ) == nil)
        #expect(DiskImageCancelBudget.urgentDeadline(
            arguments: ["/bin/sleep", "30"]
        ) == nil)
        let oneTeardown = (plain ?? 0) + (force ?? 0) + (detach ?? 0) + DiskImageCancelBudget.preemptReap
        #expect(oneTeardown < 8)
    }

    @Test func preemptedCreateUnlinksOnlyItsSparseImage() {
        let image = "/tmp/rv-inode-token.sparseimage"
        let create = [
            "/usr/bin/hdiutil", "create", "-size", "32m",
            "-fs", "Case-sensitive HFS+",
            "-volname", "rvtoken", "-type", "SPARSE", "-quiet", image,
        ]
        let plan = PreemptedDiskHelperCleanup.plan(arguments: create)
        #expect(plan == .unlinkSparseImage(image))
        #expect(plan.followUpArguments == nil)
    }

    @Test func preemptedAttachDetachesBeforeTheLockDrops() {
        let image = "/tmp/rv-inode-token.sparseimage"
        let attach = ["/usr/bin/hdiutil", "attach", "-nomount", "-plist", image]
        let plan = PreemptedDiskHelperCleanup.plan(arguments: attach)
        #expect(plan == .detachImage(image))
        // No static argv: detach takes the published devname, resolved
        // at the execution site, never the image path.
        #expect(plan.followUpArguments == nil)
        #expect(DiskImageCancelBudget.detachArguments(device: "/dev/disk4") == [
            "/usr/bin/hdiutil", "detach", "-force", "-quiet", "/dev/disk4",
        ])
        let foreign = ["/usr/bin/hdiutil", "attach", "-nomount", "-plist", "/tmp/other.sparseimage"]
        #expect(PreemptedDiskHelperCleanup.plan(arguments: foreign) == .none)
    }

    @Test func preemptedMountUnmountsBeforeTheNextHelper() {
        let mount = [
            "/sbin/mount_hfs", "-o", "nobrowse,nodev,nosuid",
            "/dev/disk3s1", "/tmp/rv-workspace",
        ]
        let plan = PreemptedDiskHelperCleanup.plan(arguments: mount)
        #expect(plan == .unmount("/tmp/rv-workspace"))
        #expect(plan.followUpArguments == ["/sbin/umount", "-f", "/tmp/rv-workspace"])
    }

    @Test func preemptedUnmountAndDetachDoNotStartAnotherHelper() {
        #expect(PreemptedDiskHelperCleanup.plan(
            arguments: ["/sbin/umount", "/tmp/rv-workspace"]
        ) == .none)
        #expect(PreemptedDiskHelperCleanup.plan(
            arguments: ["/sbin/umount", "-f", "/tmp/rv-workspace"]
        ) == .none)
        #expect(PreemptedDiskHelperCleanup.plan(
            arguments: ["/usr/bin/hdiutil", "detach", "-force", "-quiet", "/dev/disk3"]
        ) == .none)
    }

    @Test func cancelledLockWaitStaysInsideEightSecondsAndOutlastsThePeer() {
        let budget = DiskImageCancelBudget.cancelledSequenceBudget
        let peer = (DiskImageCancelBudget.unmountWindow / 2) + DiskImageCancelBudget.signalGrace
            + (DiskImageCancelBudget.unmountWindow / 2) + DiskImageCancelBudget.signalGrace
            + DiskImageCancelBudget.detachCap + DiskImageCancelBudget.signalGrace
        #expect(peer == 7.5)
        #expect(budget == peer + DiskImageCancelBudget.preemptReap)
        #expect(budget > peer)
        #expect(budget < 8)
        #expect(budget < DiskImageCancelBudget.returnBound)
        let unbounded = DiskImageCancelBudget.lockWait(elapsedSinceCancel: 0, callerDeadline: nil)
        let historicalDefault = DiskImageCancelBudget.lockWait(elapsedSinceCancel: 0, callerDeadline: 45)
        let shortSlice = DiskImageCancelBudget.lockWait(elapsedSinceCancel: 0, callerDeadline: 0.5)
        #expect(unbounded == budget)
        #expect(historicalDefault == budget)
        #expect(historicalDefault != 45)
        #expect(shortSlice == budget)
        let almostDone = DiskImageCancelBudget.lockWait(elapsedSinceCancel: 7.6, callerDeadline: 45)
        #expect(abs(almostDone - 0.15) < 0.000_001)
        #expect(7.6 + almostDone < 8)
        #expect(DiskImageCancelBudget.lockWait(elapsedSinceCancel: 9, callerDeadline: nil) == 0)
    }

    @Test func urgentHolderYieldsSoTheSecondTeardownCanRun() {
        #expect(DiskImageCancelBudget.yieldsToWaiter(otherWaiters: 1, protectThisAcquire: false))
        #expect(DiskImageCancelBudget.yieldsToWaiter(otherWaiters: 1, protectThisAcquire: true) == false)
        #expect(DiskImageCancelBudget.yieldsToWaiter(otherWaiters: 0, protectThisAcquire: false) == false)
    }

    @Test func reapAfterSigkillStopsAtTheReturnDeadline() {
        let now = Date(timeIntervalSince1970: 1_000)
        let short = DiskImageCancelBudget.reapSlice(until: now.addingTimeInterval(0.125), now: now)
        #expect(short == 0.125)
        #expect(short < DiskImageCancelBudget.preemptReap)
        #expect(
            DiskImageCancelBudget.reapSlice(until: now.addingTimeInterval(10), now: now)
                == DiskImageCancelBudget.preemptReap
        )
        #expect(DiskImageCancelBudget.reapSlice(until: now, now: now) == 0)
        let clock = DiskImageCancelClock()
        #expect(clock.deadline == nil)
        // Monotonic end: arm at the real now, first call wins, and a
        // second arm never extends the remainder.
        clock.arm()
        #expect(clock.deadline != nil)
        #expect(clock.remaining <= DiskImageCancelBudget.cancelledSequenceBudget)
        #expect(clock.remaining > DiskImageCancelBudget.cancelledSequenceBudget - 1)
        let firstRemaining = clock.remaining
        clock.arm()
        #expect(clock.remaining <= firstRemaining)
    }

    /// The fallback, arm, and spent compositions call sites used to
    /// restate now live on the clock owner's interface. The local clock
    /// wins the fallback chain, uncancelled work does not arm, the first
    /// arm still wins, and spent reads through the owner at one seam.
    @Test func cancelClockOwnerCompositions() throws {
        let fallback = Date(timeIntervalSince1970: 0)
        let clock = DiskImageCancelClock()
        clock.armIfWorkCancelled()
        #expect(clock.deadline == nil)
        #expect(
            CooperativeLaunchStop.effectiveDeadline(local: clock, fallback: fallback) == fallback
        )
        #expect(
            CooperativeLaunchStop.effectiveDeadline(local: nil, fallback: fallback) == fallback
        )
        clock.armWithSpentSinceCancel()
        let end = try #require(clock.deadline)
        let effective = try #require(
            CooperativeLaunchStop.effectiveDeadline(local: clock, fallback: fallback)
        )
        #expect(effective != fallback)
        #expect(abs(effective.timeIntervalSince(end)) < 0.05)
        #expect(clock.remaining <= DiskImageCancelBudget.cancelledSequenceBudget)
        let firstRemaining = clock.remaining
        clock.armWithSpentSinceCancel()
        #expect(clock.remaining <= firstRemaining)
        #expect(
            CooperativeLaunchStop.boundedWaitSinceCancel(
                cap: DiskImageCancelBudget.sessionDeathWait
            ) == DiskImageCancelBudget.sessionDeathWait
        )
        #expect(
            CooperativeLaunchStop.boundedWaitSinceCancel(cap: DiskImageCancelBudget.leaderReap)
                == DiskImageCancelBudget.leaderReap
        )
    }

    /// With an unarmed local clock, the shared clock armed at cancel
    /// governs before the caller's fallback.
    @Test func cancelClockEffectiveDeadlinePrefersSharedClockOverFallback() throws {
        let fallback = Date(timeIntervalSince1970: 0)
        let flag = CooperativeLaunchStop.Flag()
        CooperativeLaunchStop.install(flag)
        defer { CooperativeLaunchStop.uninstall() }
        flag.cancel()
        let effective = try #require(
            CooperativeLaunchStop.effectiveDeadline(
                local: DiskImageCancelClock(),
                fallback: fallback
            )
        )
        #expect(effective != fallback)
        #expect(effective.timeIntervalSinceNow > 0)
        #expect(
            effective.timeIntervalSinceNow
                <= DiskImageCancelBudget.cancelledSequenceBudget + 0.05
        )
    }

    @Test func failedDetachDoesNotCountAsCleanupOrAllowRetry() {
        #expect(DiskImageCancelBudget.preemptCleanupSucceeded(status: 0, timedOut: false))
        #expect(DiskImageCancelBudget.preemptCleanupSucceeded(status: 1, timedOut: false) == false)
        #expect(DiskImageCancelBudget.preemptCleanupSucceeded(status: 0, timedOut: true) == false)
        for (status, timedOut) in [(0, false), (1, false), (0, true)] as [(Int32, Bool)] {
            #expect(PreemptCleanupOutcome.afterDetach(status: status, timedOut: timedOut, output: "")
                == .mayStillAppear(busy: false))
        }
    }

    @Test func plistMissDetachesOnlyAPublishedDiskNeverTheImageOrMountPoint() {
        let image = "/tmp/rv-inode-token.sparseimage"
        let mount = "/tmp/rv-workspace"
        #expect(DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: "system-entities /dev/disk4 junk"
        ) == "/dev/disk4")
        // Real plist XML wraps the device in a string element.
        #expect(DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: "<key>dev-entry</key>\n<string>/dev/disk5s1</string>"
        ) == "/dev/disk5")
        // No device anywhere: detach by image path cannot work, so nil.
        #expect(DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: ""
        ) == nil)
        #expect(DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: mount
        ) == nil)
        #expect(DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: image
        ) == nil)
        #expect(DiskImageCancelBudget.wholeDiskDevice("/dev/disk12s3") == "/dev/disk12")
        #expect(DiskImageCancelBudget.wholeDiskDevice("/dev/disk") == nil)
        #expect(DiskImageCancelBudget.wholeDiskDevice("/tmp/disk4") == nil)
    }

    @Test func inFlightToolUsesTheCancelClockNotAFreshBudget() {
        let plain = ["/sbin/umount", "/tmp/rv-workspace"]
        let force = ["/sbin/umount", "-f", "/tmp/rv-workspace"]
        let detach = ["/usr/bin/hdiutil", "detach", "-force", "-quiet", "/dev/disk3"]
        let capped = DiskImageCancelBudget.inFlightLimit(
            callerDeadline: 45,
            spentSinceCancel: 0,
            arguments: plain
        )
        #expect(capped == DiskImageCancelBudget.cancelledDetachHelpers().plainUnmount)
        #expect(capped == 0.5)
        #expect(capped != 45)
        let spent: TimeInterval = 1
        let forceCap = DiskImageCancelBudget.inFlightLimit(
            callerDeadline: 45,
            spentSinceCancel: spent,
            arguments: force
        )
        #expect(forceCap == 0.5)
        let shared = spent + DiskImageCancelBudget.sequenceRemaining(spentSinceCancel: spent)
        #expect(shared < 8)
        #expect(shared < DiskImageCancelBudget.returnBound)
        let stacked = spent + DiskImageCancelBudget.cancelledSequenceBudget
        #expect(stacked >= 8)
        let detachCap = DiskImageCancelBudget.inFlightLimit(
            callerDeadline: 8,
            spentSinceCancel: 0,
            arguments: detach
        )
        #expect(detachCap == DiskImageCancelBudget.detachCap)
        #expect(detachCap == 5)
    }

    @Test func nonUrgentHolderYieldsToACancelledWaiter() {
        #expect(DiskImageCancelBudget.yieldsToWaiter(
            otherWaiters: 1,
            protectThisAcquire: true,
            holderIsUrgent: false
        ))
        #expect(DiskImageCancelBudget.yieldsToWaiter(
            otherWaiters: 1,
            protectThisAcquire: true,
            holderIsUrgent: true
        ) == false)
        #expect(DiskImageCancelBudget.yieldsToWaiter(
            otherWaiters: 0,
            protectThisAcquire: false,
            holderIsUrgent: false
        ) == false)
    }

    @Test func forceUnmountStaysHalfASecondSoTheSecondVolumeCanUnmount() {
        #expect(DiskImageCancelBudget.cancelledForceSlice(remaining: 7) == 0.5)
        #expect(DiskImageCancelBudget.cancelledForceSlice(remaining: 7) != 6)
        let helpers = DiskImageCancelBudget.cancelledDetachHelpers()
        let accounted = helpers.forceUnmount + DiskImageCancelBudget.signalGrace
        #expect(DiskImageCancelBudget.waiterCanUnmount(peerHold: accounted))
        let tooLong = (DiskImageCancelBudget.cancelledSequenceBudget - 1) + DiskImageCancelBudget.signalGrace
        #expect(DiskImageCancelBudget.waiterCanUnmount(peerHold: tooLong) == false)
        #expect(DiskImageCancelBudget.urgentDeadline(
            arguments: ["/sbin/umount", "-f", "/tmp/rv-workspace"]
        ) == 0.5)
        // The optional in-lock recheck is not in the sequence budget,
        // so a queued priority waiter on the cancel clock skips it.
        #expect(DiskImageCancelBudget.mayRunPublicationRecheck(
            priorityWaiterQueued: true, cancelClockArmed: true
        ) == false)
        #expect(DiskImageCancelBudget.mayRunPublicationRecheck(
            priorityWaiterQueued: true, cancelClockArmed: false
        ))
        #expect(DiskImageCancelBudget.mayRunPublicationRecheck(
            priorityWaiterQueued: false, cancelClockArmed: true
        ))
    }

    @Test func failedDetachDoesNotUnlinkAPublishedDisk() {
        #expect(diskImageMayRemoveImage(detachSucceeded: false) == false)
        #expect(diskImageMayRemoveImage(detachSucceeded: true))
    }

    @Test func preemptCleanupStaysOnItsOwnImageOrMount() {
        let image = "/tmp/rv-inode-token.sparseimage"
        let plan = PreemptedDiskHelperCleanup.detachImage(image)
        #expect(diskImageCleanupConfinedToCaller(plan))
        #expect(diskImageCleanupConfinedToCaller(.detachImage("/dev/disk3")) == false)
        #expect(diskImageCleanupConfinedToCaller(.unmount("/tmp/rv-workspace")))
    }

    /// The 8-second return starts at cancel and includes the leader reap,
    /// the session-death poll, and the detach. A fresh 7.75s after those
    /// waits is the bug `cancellationTerminatesOwnedProcessesBeforeReturn`
    /// measures with `Date` interval < 8.
    @Test func wholeCancelSequenceStaysUnderEightSeconds() {
        let reap = DiskImageCancelBudget.leaderReap
        let session = DiskImageCancelBudget.sessionDeathWait
        #expect(reap == 0.25)
        #expect(session == 2)
        let reapThenFresh = reap + DiskImageCancelBudget.cancelledSequenceBudget
        #expect(reapThenFresh >= 8)
        #expect(reapThenFresh >= DiskImageCancelBudget.returnBound)
        let sessionThenFresh = reap + session + DiskImageCancelBudget.cancelledSequenceBudget
        #expect(sessionThenFresh >= 8)
        #expect(DiskImageCancelBudget.wholeSequenceStaysUnderReturnBound(reap: reap, sessionWait: 0))
        #expect(DiskImageCancelBudget.wholeSequenceStaysUnderReturnBound(reap: reap, sessionWait: session))
        let shared = DiskImageCancelBudget.wholeSequenceWallTime(reap: reap, sessionWait: session)
        #expect(shared < 8)
        #expect(shared < DiskImageCancelBudget.returnBound)
        let clock = DiskImageCancelClock()
        clock.arm(spentSinceCancel: reap + session)
        #expect(clock.deadline != nil)
        let expected = DiskImageCancelBudget.sequenceRemaining(spentSinceCancel: reap + session)
        #expect(clock.remaining <= expected)
        #expect(clock.remaining > expected - 1)
        #expect(seatbeltWatchDisposition(cancelled: true, leaderDead: false) == .leaderStillAlive)
        #expect(seatbeltWatchDisposition(cancelled: true, leaderDead: false) != .lifetimeBoundaryFailed)
        #expect(seatbeltWatchDisposition(cancelled: true, leaderDead: true) == .cancelled)
        #expect(seatbeltWatchDisposition(cancelled: false, leaderDead: false) == .lifetimeBoundaryFailed)
        #expect(seatbeltWatchDisposition(cancelled: false, leaderDead: true) == .proceed)
        #expect(DiskImageCancelBudget.boundedWait(spentSinceCancel: reap, cap: session) == session)
        #expect(DiskImageCancelBudget.boundedWait(spentSinceCancel: 7.6, cap: session) < 1)
    }

    /// A busy detach is not cleanup. The lock stays held and the attach is
    /// not retried while that disk is still published.
    @Test func busyDetachIsNotSuccessAndDoesNotDropTheLock() {
        let output = "hdiutil: detach failed - Resource busy"
        #expect(diskImageDetachIsBusy(status: 1, timedOut: false, output: output))
        #expect(PreemptCleanupOutcome.afterDetach(status: 1, timedOut: false, output: output)
            == .mayStillAppear(busy: true))
        #expect(DiskImageCancelBudget.preemptCleanupSucceeded(status: 1, timedOut: false) == false)
    }

    /// A timeout after the attach process was reaped still has to detach.
    /// A helper that is still alive is not detached: it can still publish.
    @Test func reapedAttachTimeoutStillDetaches() {
        let image = "/tmp/rv-inode-token.sparseimage"
        let plan = PreemptedDiskHelperCleanup.detachImage(image)
        #expect(diskImageMustDetachBeforeUnlock(
            cleanup: plan,
            helperStillAlive: false,
            preempted: false,
            timedOut: true,
            status: -1
        ))
        #expect(diskImageMustDetachBeforeUnlock(
            cleanup: plan,
            helperStillAlive: true,
            preempted: false,
            timedOut: true,
            status: -1
        ) == false)
        #expect(diskImageMustDetachBeforeUnlock(
            cleanup: .none,
            helperStillAlive: false,
            preempted: false,
            timedOut: true,
            status: -1
        ) == false)
    }

    /// A tree copy longer than the time left on the one cancel clock stops
    /// before it consumes the detach slice. The return stays under 8 seconds.
    /// `returnBound` and `detachCap` are unchanged.
    @Test func largeCopyStopsBeforeDetachAndStaysUnderEightSeconds() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let timeLeft = DiskImageCancelBudget.cancelledSequenceBudget
        let budget = DiskImageCancelBudget.copyBudget(timeLeft: timeLeft)
        #expect(budget != nil)
        #expect((budget ?? 0) + DiskImageCancelBudget.detachCap <= timeLeft)
        #expect(DiskImageCancelBudget.detachStillFits(afterCopy: budget ?? 0, timeLeft: timeLeft))
        let tiny: TimeInterval = 0.01
        #expect(tiny < (budget ?? 0))
        let tinyWall = DiskImageCancelBudget.cancelReturnWithClippedCopy(
            copySeconds: tiny,
            timeLeft: timeLeft
        )
        #expect(tinyWall < 8)
        let now = Date(timeIntervalSince1970: 10_000)
        #expect(DiskImageCancelBudget.copyMayContinue(
            deadline: now.addingTimeInterval(timeLeft),
            now: now
        ))
        #expect(DiskImageCancelBudget.copyMayContinue(
            deadline: now.addingTimeInterval(DiskImageCancelBudget.detachCap),
            now: now
        ) == false)
        #expect(DiskImageCancelBudget.copyMayContinue(deadline: nil, now: now))
        let shared = DiskImageCancelBudget.wholeSequenceWallTime(reap: 0.25, sessionWait: 2)
        #expect(shared < 8)
        #expect(shared == DiskImageCancelBudget.cancelledSequenceBudget)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-copy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source")
        let destURL = root.appendingPathComponent("dest")
        let payload = Data(repeating: 7, count: 256 * 1024)
        try payload.write(to: sourceURL)
        _ = FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let source = try FileHandle(forReadingFrom: sourceURL)
        let destination = try FileHandle(forWritingTo: destURL)
        defer {
            try? source.close()
            try? destination.close()
        }
        let started = Date()
        let allowance: TimeInterval = 0.12
        let deadline = started.addingTimeInterval(DiskImageCancelBudget.detachCap + allowance)
        #expect(DiskImageCancelBudget.copyMayContinue(deadline: deadline, now: started))
        // Live clock. The copy budget above the detach reserve is armed on
        // the first byte check, and every check reads `Date()`. A short
        // sleep after the first slice spends that budget, so one chunk is
        // written and the rest of the 256KB file is not.
        var copyDeadline: Date?
        var byteChecks = 0
        let copied = copyFileLeavingDetachReserve(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { point in
                if point == .xattr { return false }
                byteChecks += 1
                if copyDeadline == nil {
                    copyDeadline = Date().addingTimeInterval(DiskImageCancelBudget.detachCap + 0.4)
                }
                if byteChecks >= 3 {
                    Thread.sleep(forTimeInterval: 0.5)
                }
                return DiskImageCancelBudget.copyMayContinue(deadline: copyDeadline, now: Date())
            },
            copyXattr: { _, _ in true }
        )
        #expect(copied == false)
        let written = try Data(contentsOf: destURL)
        #expect(written.isEmpty == false)
        #expect(written.count <= 64 * 1024)
        #expect(written.count < payload.count)
        let elapsed = Date().timeIntervalSince(started)
        #expect(elapsed < DiskImageCancelBudget.returnBound)
        let wall = DiskImageCancelBudget.cancelReturnWithClippedCopy(
            copySeconds: elapsed,
            timeLeft: timeLeft
        )
        #expect(wall < 8)
        #expect(wall < DiskImageCancelBudget.returnBound)
        #expect(diskImageLockWaitIsExpired(cancelled: false, cancelClockSpent: true) == false)
        #expect(diskImageLockWaitIsExpired(cancelled: true, cancelClockSpent: true))
        #expect(diskImageLockWaitIsExpired(cancelled: true, cancelClockSpent: false) == false)
        let peerNow = Date(timeIntervalSince1970: 8_000)
        #expect(diskImageAcquireSliceDeadline(
            armed: nil,
            now: peerNow,
            slice: 45,
            peerHoldsLock: true
        ) == nil)
        let armed = diskImageAcquireSliceDeadline(
            armed: nil,
            now: peerNow,
            slice: 45,
            peerHoldsLock: false
        )
        #expect(armed == peerNow.addingTimeInterval(45))
        #expect(diskImageAcquireSliceDeadline(
            armed: armed,
            now: peerNow.addingTimeInterval(30),
            slice: 45,
            peerHoldsLock: false
        ) == armed)
        #expect(diskImagePeerWaitFailsBoundary(peerHoldsLock: true, acquireSliceSpent: true) == false)
        #expect(diskImagePeerWaitFailsBoundary(
            peerHoldsLock: true,
            acquireSliceSpent: true,
            peerWaitSpent: false
        ) == false)
        #expect(diskImagePeerWaitFailsBoundary(
            peerHoldsLock: true,
            acquireSliceSpent: false,
            peerWaitSpent: true
        ))
        #expect(diskImagePeerWaitFailsBoundary(peerHoldsLock: false, acquireSliceSpent: true))
        #expect(DiskImageCancelBudget.peerAcquireWait == 120)
        #expect(DiskImageCancelBudget.peerAcquireWait > 45)
        #expect(DiskImageCancelBudget.peerAcquireWait < 30 * 60)
        #expect(DiskImageCancelBudget.peerAcquireWait != DiskImageCancelBudget.returnBound)
        #expect(diskImageLockWaitIsExpired(
            cancelled: false,
            cancelClockSpent: false,
            acquireSliceSpent: true
        ))
        #expect(diskImageLockWaitIsExpired(
            cancelled: false,
            cancelClockSpent: true,
            acquireSliceSpent: false
        ) == false)
        #expect(diskImageLockWaitIsExpired(
            cancelled: true,
            cancelClockSpent: false,
            acquireSliceSpent: true
        ) == false)
    }

    /// The closure returns while the helper is alive. The publication hold
    /// blocks the next attach. Umount still proceeds, so a cancelled peer
    /// can unmount instead of spinning out the shard.
    @Test func closureReturnsWhileHelperAliveAndBusyDoesNotSpin() {
        let image = "/tmp/rv-inode-token.sparseimage"
        #expect(diskImageMayStartHelper(
            publicationHeld: true,
            arguments: ["/usr/bin/hdiutil", "attach", "-nomount", "-plist", image]
        ) == false)
        #expect(diskImageMayStartHelper(
            publicationHeld: true,
            arguments: ["/usr/bin/hdiutil", "create", "-quiet", image]
        ) == false)
        #expect(diskImageMayStartHelper(
            publicationHeld: true,
            arguments: ["/sbin/mount_hfs", "-o", "nobrowse", "/dev/disk2s1", "/tmp/ws"]
        ) == false)
        #expect(diskImageMayStartHelper(
            publicationHeld: true,
            arguments: ["/sbin/umount", "/tmp/ws"]
        ))
        #expect(diskImageMayStartHelper(
            publicationHeld: true,
            arguments: ["/usr/bin/hdiutil", "detach", "-force", "-quiet", image]
        ))
        #expect(diskImageMayStartHelper(
            publicationHeld: false,
            arguments: ["/usr/bin/hdiutil", "attach", "-nomount", "-plist", image]
        ))
        #expect(DiskImageCancelBudget.returnBound == 8)
    }

    @Test func oneImageUnderItsAliasesIsTheSamePath() {
        let alias = "/private/var/folders/ab/rv-inode-token.sparseimage"
        let local = "/var/folders/ab/rv-inode-token.sparseimage"
        #expect(diskImageSamePath(local, alias))
        #expect(diskImageSamePath(
            "/tmp/rv-inode-token.sparseimage",
            "/private/tmp/rv-inode-token.sparseimage"
        ))
        #expect(diskImageSamePath(
            "/private/var/folders/ab/rv-inode-token.sparseimage",
            "/System/Volumes/Data/private/var/folders/ab/rv-inode-token.sparseimage"
        ))
        #expect(diskImageSamePath(
            "/tmp/link/rv-inode-token.sparseimage",
            "/private/var/folders/ab/rv-inode-token.sparseimage"
        ))
    }

    /// The recheck's sleep, `hdiutil info` and stat are clipped to the cancel
    /// clock. What it decides is in `DiskHoldTests`.
    @Test func recheckStopsOnTheCancelClock() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let now = Date(timeIntervalSince1970: 50_000)
        let bound = now.addingTimeInterval(DiskImageCancelBudget.returnBound)
        let late = now.addingTimeInterval(7.74)
        let sleep = diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: bound,
            now: late
        )
        let info = diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptReap,
            cancelDeadline: bound,
            now: late.addingTimeInterval(sleep)
        )
        #expect(sleep < DiskImageCancelBudget.preemptCleanup)
        #expect(late.addingTimeInterval(sleep + info) <= bound)
        #expect(diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: nil,
            now: now
        ) == DiskImageCancelBudget.preemptCleanup)
        let armed = Date(timeIntervalSince1970: 70_000)
        let clockEnd = armed.addingTimeInterval(DiskImageCancelBudget.cancelledSequenceBudget)
        let acquired = armed.addingTimeInterval(7)
        let clippedSleep = diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: clockEnd,
            now: acquired
        )
        let clippedInfo = diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptReap,
            cancelDeadline: clockEnd,
            now: acquired.addingTimeInterval(clippedSleep)
        )
        let afterInfo = acquired.addingTimeInterval(clippedSleep + clippedInfo)
        #expect(publicationStatMayRun(cancelDeadline: clockEnd, now: afterInfo) == false)
        #expect(publicationStatMayRun(cancelDeadline: nil, now: afterInfo))
        #expect(afterInfo <= armed.addingTimeInterval(DiskImageCancelBudget.returnBound))
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-gate-stat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let present = root.appendingPathComponent("rv-inode-TOKEN.sparseimage")
        _ = FileManager.default.createFile(atPath: present.path, contents: Data("x".utf8))
        #expect(diskImageSparseFileIsDefinitivelyGone(present.path) == false)
        #expect(diskImageSparseFileIsDefinitivelyGone(root.appendingPathComponent("missing").path))
    }

    /// A stat that starts with time left stops on the cancel clock, including
    /// the shared clock when the local deadline is nil.
    @Test func statStopsOnTheClock() {
        let armed = Date(timeIntervalSince1970: 90_000)
        let clockEnd = armed.addingTimeInterval(DiskImageCancelBudget.cancelledSequenceBudget)
        let acquired = armed.addingTimeInterval(7)
        let sleep = diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: clockEnd,
            now: acquired
        )
        #expect(sleep == DiskImageCancelBudget.preemptCleanup)
        let afterFastInfo = acquired.addingTimeInterval(sleep)
        let left = clockEnd.timeIntervalSince(afterFastInfo)
        #expect(diskImageRecheckStatBudget(cancelDeadline: clockEnd, now: afterFastInfo) == .limited(left))
        #expect(publicationStatMayRun(cancelDeadline: clockEnd, now: afterFastInfo))
        #expect(afterFastInfo.addingTimeInterval(left) <= armed.addingTimeInterval(DiskImageCancelBudget.returnBound))
        let parked = armed.addingTimeInterval(1.5)
        let parkedLeft = clockEnd.timeIntervalSince(parked)
        #expect(diskImageRecheckStatBudget(cancelDeadline: clockEnd, now: parked) == .limited(parkedLeft))
        #expect(parked.addingTimeInterval(parkedLeft) <= armed.addingTimeInterval(DiskImageCancelBudget.returnBound))
        #expect(publicationStatMayRun(
            cancelDeadline: diskImageRecheckStatDeadline(local: nil, shared: clockEnd),
            now: clockEnd
        ) == false)
        #expect(diskImageRecheckStatBudget(cancelDeadline: nil, now: clockEnd) == .uncancelled)
        #expect(diskImageRecheckStatDeadline(local: nil, shared: clockEnd) == clockEnd)
        #expect(diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: diskImageRecheckStatDeadline(local: nil, shared: clockEnd),
            now: clockEnd
        ) == 0)
        #expect(diskImageRecheckAllowance(
            budget: DiskImageCancelBudget.preemptCleanup,
            cancelDeadline: diskImageRecheckStatDeadline(local: nil, shared: nil),
            now: armed
        ) == DiskImageCancelBudget.preemptCleanup)
        #expect(publicationStatMayRun(cancelDeadline: nil, now: armed))
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let skippedCalls = StatCallCount()
        #expect(diskImageWaitForStat(allowance: 0) {
            skippedCalls.value += 1
            return true
        } == nil)
        #expect(skippedCalls.value == 0)
        #expect(diskImageWaitForStat(allowance: nil) { false } == false)
        let releaseStat = StatCallCount()
        let clipped = Date()
        #expect(diskImageWaitForStat(allowance: 0.05) {
            releaseStat.waitForRelease()
            return true
        } == nil)
        #expect(releaseStat.value == 0)
        #expect(Date().timeIntervalSince(clipped) < 0.2)
        #expect(Date().timeIntervalSince(clipped) < DiskImageCancelBudget.returnBound)
        releaseStat.release()
        #expect(diskImageInterruptedReadMayRetry(errnoValue: EINTR, clockAllowsAnotherCall: false) == false)
        #expect(diskImageInterruptedReadMayRetry(errnoValue: EINTR, clockAllowsAnotherCall: true))
        #expect(diskImageInterruptedReadMayRetry(errnoValue: EIO, clockAllowsAnotherCall: true) == false)
        let dueCalls = StatCallCount()
        #expect(diskImageStatObservingCancelClock(
            localDeadline: nil,
            sharedDeadline: clockEnd,
            now: clockEnd
        ) {
            dueCalls.value += 1
            return true
        } == nil)
        #expect(dueCalls.value == 0)
        #expect(diskImageStatObservingCancelClock(
            localDeadline: nil,
            sharedDeadline: nil,
            now: armed
        ) { false } == false)
    }

    /// A `stat` that keeps running does not hold the waiter. Darwin does not
    /// make `stat` return `EINTR`, so the waiter leaves at the clock and is
    /// not the thread inside `stat`.
    @Test func blockingCallsStopOnTheCancelClockAndLeaveTheWorker() {
        let slice = Date(timeIntervalSince1970: 100_000).addingTimeInterval(45)
        let armed = Date(timeIntervalSince1970: 100_000)
        let clockEnd = armed.addingTimeInterval(DiskImageCancelBudget.cancelledSequenceBudget)
        #expect(diskImageListedInfoBudget(
            sliceDeadline: slice,
            localDeadline: nil,
            sharedDeadline: clockEnd,
            now: clockEnd
        ) == 0)
        let atSevenFive = armed.addingTimeInterval(7.5)
        let infoLeft = diskImageListedInfoBudget(
            sliceDeadline: slice,
            localDeadline: nil,
            sharedDeadline: clockEnd,
            now: atSevenFive
        )
        #expect(infoLeft == 0.25)
        #expect(infoLeft < 1)
        #expect(atSevenFive.addingTimeInterval(infoLeft) <= armed.addingTimeInterval(DiskImageCancelBudget.returnBound))
        #expect(diskImageListedInfoBudget(
            sliceDeadline: slice,
            localDeadline: nil,
            sharedDeadline: nil,
            now: armed
        ) == 1)
        let copyAllowance = diskImageTreeSyscallAllowance(deadline: clockEnd, now: armed) ?? -1
        #expect(copyAllowance == DiskImageCancelBudget.cancelledSequenceBudget - DiskImageCancelBudget.detachCap)
        #expect(armed.addingTimeInterval(copyAllowance) <= armed.addingTimeInterval(DiskImageCancelBudget.returnBound))
        #expect(diskImageTreeSyscallAllowance(deadline: nil, now: armed) == nil)
        #expect(diskImageTreeSyscallAllowance(deadline: clockEnd, now: clockEnd) == 0)
        let treeStop = diskImageTreeCopyStop(deadline: clockEnd, now: armed)
        #expect(treeStop == armed.addingTimeInterval(copyAllowance))
        #expect(diskImageMountStatAllowance(sharedDeadline: nil, now: armed) == .uncancelled)
        #expect(diskImageMountStatAllowance(sharedDeadline: clockEnd, now: clockEnd) == .skip)
        let parked = armed.addingTimeInterval(1.5)
        #expect(diskImageMountStatAllowance(sharedDeadline: clockEnd, now: parked) == .limited(clockEnd.timeIntervalSince(parked)))
        let callerID = ObjectIdentifier(Thread.current)
        let onCaller = StatCallCount()
        let release = StatCallCount()
        let gate = DeadlineGate()
        let started = Date()
        let stopped = diskImageStatObservingCancelClock(
            localDeadline: nil,
            sharedDeadline: nil,
            liveDeadline: { gate.date }
        ) {
            if ObjectIdentifier(Thread.current) == callerID {
                onCaller.value = 1
            }
            gate.date = Date().addingTimeInterval(0.05)
            release.waitForRelease()
            return true
        }
        #expect(stopped == nil)
        #expect(onCaller.value == 0)
        #expect(release.value == 0)
        #expect(Date().timeIntervalSince(started) < 0.2)
        #expect(Date().timeIntervalSince(started) < DiskImageCancelBudget.returnBound)
        release.release()
        let flag = CooperativeLaunchStop.Flag()
        CooperativeLaunchStop.install(flag)
        defer { CooperativeLaunchStop.uninstall() }
        #expect(diskImageLiveCancelDeadline() == nil)
        flag.cancel()
        let live = diskImageLiveCancelDeadline()
        #expect(live != nil)
        #expect(live!.timeIntervalSinceNow < DiskImageCancelBudget.returnBound)
        #expect(live!.timeIntervalSinceNow <= DiskImageCancelBudget.cancelledSequenceBudget + 0.05)
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
    }

    /// A directory walk stops while the detach reserve is still left.
    @Test func directoryListingStopsForTheDetachReserve() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-list-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<8 {
            _ = FileManager.default.createFile(
                atPath: root.appendingPathComponent("file-\(index)").path,
                contents: Data("x".utf8)
            )
        }
        var checks = 0
        let stopped = readDirectoryNamesStoppingForDetachReserve(root.path) {
            checks += 1
            return checks <= 1
        }
        #expect(stopped == nil)
        #expect(checks >= 1)
        let now = Date(timeIntervalSince1970: 20_000)
        #expect(DiskImageCancelBudget.copyMayContinue(
            deadline: now.addingTimeInterval(DiskImageCancelBudget.detachCap),
            now: now
        ) == false)
        #expect(DiskImageCancelBudget.detachCap == 5)
        #expect(DiskImageCancelBudget.returnBound == 8)
        let listed = readDirectoryNamesStoppingForDetachReserve(root.path) { true }
        #expect(listed?.count == 8)
    }

    /// A cancelled publish does not ftruncate the saved file, and a clock
    /// stop is not success even when a row was already rejected.
    @Test func cancelledPublishDoesNotCommitATruncatedTree() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-publish-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalURL = root.appendingPathComponent("saved")
        let sourceURL = root.appendingPathComponent("volume")
        let originalBytes = Data(repeating: 0x41, count: 200_000)
        let sourceBytes = Data(repeating: 0x42, count: 200_000)
        try originalBytes.write(to: originalURL)
        try sourceBytes.write(to: sourceURL)
        let original = try FileHandle(forUpdating: originalURL)
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? original.close()
            try? source.close()
        }
        var xattrCalled = false
        let published = replaceOriginalOnlyAfterStagedCopy(
            source: source.fileDescriptor,
            original: original.fileDescriptor,
            originalPath: originalURL.path,
            mayContinue: { _ in false },
            copyXattr: { _, _ in
                xattrCalled = true
                return true
            }
        )
        #expect(published.committed == false)
        #expect(published.reachedTruncate == false)
        #expect(published.mayRenameOntoWorkspace)
        #expect(xattrCalled == false)
        #expect(try Data(contentsOf: originalURL) == originalBytes)
        #expect(mayReplaceSavedFile(stagedCopyFinished: true, clockAllowsCopy: false) == false)
        #expect(mayReplaceSavedFile(stagedCopyFinished: false, clockAllowsCopy: true) == false)
        try source.seek(toOffset: 0)
        var chunks = 0
        let partial = replaceOriginalOnlyAfterStagedCopy(
            source: source.fileDescriptor,
            original: original.fileDescriptor,
            mayContinue: { point in
                if point == .xattr { return false }
                chunks += 1
                return chunks <= 1
            },
            copyXattr: { _, _ in
                xattrCalled = true
                return true
            }
        )
        #expect(partial.committed == false)
        #expect(partial.reachedTruncate == false)
        #expect(partial.originalIntact)
        #expect(xattrCalled == false)
        #expect(try Data(contentsOf: originalURL) == originalBytes)
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
    }

    /// The xattr copy uses the same clock as the 64KB byte copy and stops
    /// while the detach reserve is still left.
    @Test func xattrCopyStopsBeforeTheDetachReserveIsGone() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-xattr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source")
        let destURL = root.appendingPathComponent("dest")
        let payload = Data(repeating: 9, count: 96 * 1024)
        try payload.write(to: sourceURL)
        _ = FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let source = try FileHandle(forReadingFrom: sourceURL)
        let destination = try FileHandle(forWritingTo: destURL)
        defer {
            try? source.close()
            try? destination.close()
        }
        let now = Date(timeIntervalSince1970: 80_000)
        let reserve = now.addingTimeInterval(DiskImageCancelBudget.detachCap)
        var xattrCalled = false
        let copied = copyFileLeavingDetachReserve(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { point in
                if point == .xattr {
                    return DiskImageCancelBudget.copyMayContinue(deadline: reserve, now: now)
                }
                return true
            },
            copyXattr: { _, _ in
                xattrCalled = true
                return true
            }
        )
        #expect(copied == false)
        #expect(xattrCalled == false)
        #expect(DiskImageCancelBudget.copyMayContinue(deadline: reserve, now: now) == false)
        #expect(DiskImageCancelBudget.detachStillFits(
            afterCopy: 0,
            timeLeft: DiskImageCancelBudget.detachCap
        ))
        #expect(DiskImageCancelBudget.detachCap == 5)
        #expect(DiskImageCancelBudget.returnBound == 8)
        let written = try Data(contentsOf: destURL)
        #expect(written == payload)
        try assertXattrCopyStopsBeforeDetachReserve()
    }

    /// `ftruncate` has already run. The backup restore uses the clock. A
    /// short restore must not leave the truncated bytes, and it must not
    /// be renamed onto the workspace.
    @Test func shortRestoreAfterTruncateDoesNotReplaceTheWorkspace() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalURL = root.appendingPathComponent("saved")
        let sourceURL = root.appendingPathComponent("volume")
        let originalBytes = Data(repeating: 0x41, count: 200_000)
        let sourceBytes = Data(repeating: 0x42, count: 64)
        try originalBytes.write(to: originalURL)
        try sourceBytes.write(to: sourceURL)
        let original = try FileHandle(forUpdating: originalURL)
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? original.close()
            try? source.close()
        }
        let outcome = replaceOriginalOnlyAfterStagedCopy(
            source: source.fileDescriptor,
            original: original.fileDescriptor,
            originalPath: originalURL.path,
            mayContinue: { point in
                if point == .xattr { return true }
                let size = descriptorSize(original.fileDescriptor) ?? -1
                return size != 0
            },
            copyXattr: { _, _ in true }
        )
        #expect(outcome.reachedTruncate)
        #expect(outcome.committed == false)
        #expect(outcome.mayRenameOntoWorkspace == false)
        #expect(try Data(contentsOf: originalURL) == originalBytes)
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
    }

    /// When the restore fails too, the backup is the last good copy: it is
    /// kept and named, never deleted.
    @Test func aBackupThatCouldNotBePutBackIsKept() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-kept-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalURL = root.appendingPathComponent("saved")
        let sourceURL = root.appendingPathComponent("volume")
        let originalBytes = Data(repeating: 0x41, count: 200_000)
        try originalBytes.write(to: originalURL)
        try Data(repeating: 0x42, count: 64).write(to: sourceURL)
        let original = try FileHandle(forUpdating: originalURL)
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? original.close()
            try? source.close()
        }
        let outcome = replaceOriginalOnlyAfterStagedCopy(
            source: source.fileDescriptor,
            original: original.fileDescriptor,
            // No such folder: the renames that would put the backup there fail.
            originalPath: root.appendingPathComponent("gone/saved").path,
            mayContinue: { point in
                point == .xattr || descriptorSize(original.fileDescriptor) != 0
            },
            copyXattr: { _, _ in true }
        )
        #expect(outcome.originalIntact == false)
        #expect(outcome.mayRenameOntoWorkspace == false)
        #expect(outcome.reportsUnrestored(nil))
        let kept = try #require(outcome.retainedBackup)
        defer { try? FileManager.default.removeItem(atPath: kept) }
        #expect(try Data(contentsOf: URL(fileURLWithPath: kept)) == originalBytes)
    }

    /// The backup lives on `temporaryDirectory`. The saved inode does not.
    /// `rename` across those volumes is `EXDEV`. A short restore must not
    /// leave the truncated file where the saved tree is.
    @Test func shortRestoreAcrossDevicesDoesNotLeaveTheTruncatedInode() throws {
        let temporary = FileManager.default.temporaryDirectory
        let (other, cleanup) = try crossDeviceRestoreDirectory(beside: temporary)
        defer { cleanup() }
        #expect(diskImageSameDevice(temporary.path, other.path) == false)
        let originalURL = other.appendingPathComponent(".rv-saved-token")
        let sourceURL = other.appendingPathComponent("volume")
        let originalBytes = Data(repeating: 0x41, count: 200_000)
        let sourceBytes = Data(repeating: 0x42, count: 64)
        try originalBytes.write(to: originalURL)
        try sourceBytes.write(to: sourceURL)
        let original = try FileHandle(forUpdating: originalURL)
        let source = try FileHandle(forReadingFrom: sourceURL)
        defer {
            try? original.close()
            try? source.close()
        }
        let outcome = replaceOriginalOnlyAfterStagedCopy(
            source: source.fileDescriptor,
            original: original.fileDescriptor,
            originalPath: originalURL.path,
            mayContinue: { point in
                if point == .xattr { return true }
                let size = descriptorSize(original.fileDescriptor) ?? -1
                return size != 0
            },
            copyXattr: { _, _ in true }
        )
        #expect(outcome.reachedTruncate)
        #expect(outcome.committed == false)
        #expect(outcome.mayRenameOntoWorkspace == false)
        if FileManager.default.fileExists(atPath: originalURL.path) {
            #expect(try Data(contentsOf: originalURL) == originalBytes)
        } else {
            #expect(FileManager.default.fileExists(atPath: originalURL.path) == false)
        }
        let leftover = (try? Data(contentsOf: originalURL)) ?? Data([0])
        #expect(leftover.isEmpty == false)
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
    }

    /// A clock stop at `ftruncate` is not a finished failure: the parked
    /// worker can still truncate. The tri-state result must say so (nil),
    /// and a finished truncate still reports true.
    @Test func ftruncateClockStopIsNotAFinishedFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-ftruncate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("saved")
        try Data(repeating: 0x41, count: 128).write(to: url)
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        withSpentCopyClock {
            #expect(diskImageFtruncateWithinCopyClock(handle.fileDescriptor, 0) == nil)
        }
        #expect(try Data(contentsOf: url).count == 128)
        #expect(diskImageFtruncateWithinCopyClock(handle.fileDescriptor, 0) == true)
        #expect(try Data(contentsOf: url).count == 0)
    }

    /// An attribute larger than the copy window still copies: the get
    /// and set run whole on clocked workers instead of failing the tree.
    @Test func xattrLargerThanTheWindowStillCopies() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-xattr-large-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source")
        let destURL = root.appendingPathComponent("dest")
        _ = FileManager.default.createFile(atPath: sourceURL.path, contents: Data("src".utf8))
        _ = FileManager.default.createFile(atPath: destURL.path, contents: Data("dst".utf8))
        let source = try FileHandle(forUpdating: sourceURL)
        let destination = try FileHandle(forUpdating: destURL)
        defer {
            try? source.close()
            try? destination.close()
        }
        let name = "user.rv-large"
        // 3_000 fits the Linux VFS xattr ceiling (65_536) and ext4's
        // single-block limit; chunkBytes below makes it larger than the
        // copy window so the whole-value branch still runs.
        let value = [UInt8](repeating: 7, count: 3_000)
        try #require(writeXattr(source.fileDescriptor, name, value))
        // A stale destination-only attribute must not survive the copy.
        try #require(writeXattr(destination.fileDescriptor, "user.rv-stale", [1]))
        // An empty value is a value: the old one must not stay either.
        try #require(writeXattr(source.fileDescriptor, "user.rv-empty", []))
        try #require(writeXattr(destination.fileDescriptor, "user.rv-empty", Array("old".utf8)))
        let copied = copyXattrsObservingClock(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            chunkBytes: 1_024
        ) { true }
        #expect(copied)
        #expect(readXattr(destination.fileDescriptor, name) == value)
        #expect(readXattr(destination.fileDescriptor, "user.rv-empty") == [])
        #expect(readXattr(destination.fileDescriptor, "user.rv-stale") == nil)
    }

    /// A clock-stopped copy is not a finished failure: `createSaved`
    /// fences the workspace rename on `.stopped` because a parked
    /// write can still land in the new inode.
    @Test func copyOutcomeDistinguishesStoppedFromFinishedFailure() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-copy-outcome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sourceURL = root.appendingPathComponent("source")
        let destURL = root.appendingPathComponent("dest")
        try Data("payload".utf8).write(to: sourceURL)
        _ = FileManager.default.createFile(atPath: destURL.path, contents: nil)
        let source = try FileHandle(forReadingFrom: sourceURL)
        let destination = try FileHandle(forWritingTo: destURL)
        defer {
            try? source.close()
            try? destination.close()
        }
        #expect(copyFileLeavingDetachReserveOutcome(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { _ in false },
            copyXattr: { _, _ in true }
        ) == .stopped)
        // Reading a write-only descriptor is a finished syscall failure.
        #expect(copyFileLeavingDetachReserveOutcome(
            from: destination.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { _ in true },
            copyXattr: { _, _ in true }
        ) == .failed)
        #expect(copyFileLeavingDetachReserveOutcome(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { _ in true },
            copyXattr: { _, _ in true }
        ) == .finished)
        #expect(copyFileLeavingDetachReserveOutcome(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            mayContinue: { _ in true },
            copyXattr: { _, _ in false }
        ) == .failed)
    }

    /// Completion wakes the waiter; 2,000 trivial syscalls must not
    /// each pay a poll interval (that was ~1.5 ms per call).
    @Test func waitForStatDoesNotPayAPollIntervalPerCall() {
        let started = Date()
        var finished = 0
        for _ in 0..<2_000 {
            if diskImageWaitForStat(allowance: nil, liveDeadline: { nil }, stat: { true }) == true {
                finished += 1
            }
        }
        #expect(finished == 2_000)
        #expect(Date().timeIntervalSince(started) < 2)
    }

    /// The worker's descriptor is duplicated on the caller. A worker that
    /// starts only after the caller stopped waiting and closed its fd must
    /// still act on the original file, not on whatever reused that number.
    @Test func waitForStatDuplicatesOnTheCallerBeforeHandOff() throws {
        final class InodeBox: @unchecked Sendable { var inode: UInt64 = 0 }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-dup-handoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)
        let fd = open(first.path, O_RDONLY | O_CLOEXEC)
        try #require(fd >= 0)
        var original = stat()
        try #require(fstat(fd, &original) == 0)

        let gate = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        let box = InodeBox()
        let result = diskImageWaitForStat(duplicating: fd, allowance: 0.05, liveDeadline: { nil }) { copy in
            gate.wait()
            var status = stat()
            if fstat(copy, &status) == 0 { box.inode = UInt64(status.st_ino) }
            done.signal()
            return true
        }
        #expect(result == nil)
        close(fd)
        let reused = open(second.path, O_RDONLY | O_CLOEXEC)
        defer { if reused >= 0 { close(reused) } }
        gate.signal()
        done.wait()
        #expect(box.inode == UInt64(original.st_ino))
    }

    /// A spent copy clock must not run these on the caller. `a044874d` still
    /// chmod/rmdir/unlink/rename/open/fstat/fgetxattr/fsetxattr/realpath-fallback
    /// here, so the file changes and the attribute lands. No sleep: allowance 0
    /// does not start the syscall.
    @Test func spentCopyClockDoesNotRunCallerVnodeCalls() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-clock-vnode-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        let linked = target.path.withCString { targetPath in
            link.path.withCString { linkPath in
                symlink(targetPath, linkPath)
            }
        }
        #expect(linked == 0)
        let workspace = try #require(WorkingDirectory(validating: link.path))
        let resolvedWhileOpen = resolvedWorkspacePath(workspace)
        #expect(resolvedWhileOpen != link.path)

        let directory = root.appendingPathComponent("mode", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        #expect(diskImageChmodWithinCopyClock(directory.path, 0o755) == true)
        let modeBefore = try #require(posixMode(directory.path))
        #expect(modeBefore == 0o755)

        let doomed = root.appendingPathComponent("doomed", isDirectory: true)
        try FileManager.default.createDirectory(at: doomed, withIntermediateDirectories: true)
        let kept = root.appendingPathComponent("kept")
        try Data("stay".utf8).write(to: kept)
        let originalURL = root.appendingPathComponent("original")
        let backupURL = root.appendingPathComponent("backup")
        try Data("old".utf8).write(to: originalURL)
        try Data("new".utf8).write(to: backupURL)
        let backup = try FileHandle(forReadingFrom: backupURL)
        let sized = try FileHandle(forReadingFrom: originalURL)
        defer {
            try? backup.close()
            try? sized.close()
        }
        let knownSize = descriptorSize(sized.fileDescriptor)
        #expect(knownSize == 3)

        let sourceURL = root.appendingPathComponent("xsrc")
        let destURL = root.appendingPathComponent("xdst")
        _ = FileManager.default.createFile(atPath: sourceURL.path, contents: Data("src".utf8))
        _ = FileManager.default.createFile(atPath: destURL.path, contents: Data("dst".utf8))
        let source = try FileHandle(forUpdating: sourceURL)
        let destination = try FileHandle(forUpdating: destURL)
        defer {
            try? source.close()
            try? destination.close()
        }
        let name = "user.rv-clock"
        let value: [UInt8] = [9, 8, 7]
        #expect(writeXattr(source.fileDescriptor, name, value))

        try withSpentCopyClock {
            let allowance = diskImageTreeSyscallAllowance(
                deadline: CooperativeLaunchStop.cancelClock?.deadline
            )
            #expect(allowance == 0)
            let stopped = resolvedWorkspacePath(workspace)
            #expect(stopped == link.path)
            #expect(stopped != resolvedWhileOpen)
            // Compilation must not consume that raw symlink spelling.
            switch compileFirstSliceProfile(workspace: workspace) {
            case .failure(.workspacePathUnresolvable):
                break
            case .failure(let other):
                Issue.record("stopped realpath compiled with wrong failure: \(other)")
            case .success:
                Issue.record("stopped realpath compiled a profile from the raw spelling")
            }

            #expect(diskImageChmodWithinCopyClock(directory.path, 0o700) == nil)
            #expect(diskImageRmdirWithinCopyClock(doomed.path) == nil)
            #expect(FileManager.default.fileExists(atPath: doomed.path))

            #expect(diskImageUnlinkWithinCopyClock(kept.path) == nil)
            let keptBytes = try Data(contentsOf: kept)
            #expect(keptBytes == Data("stay".utf8))

            #expect(installBackupByRename(
                backupURL,
                over: originalURL.path,
                backup: backup.fileDescriptor
            ) == false)
            let afterRename = try Data(contentsOf: originalURL)
            #expect(afterRename == Data("old".utf8))
            #expect(installBackupFile(
                backupURL,
                over: originalURL.path,
                backup: backup.fileDescriptor,
                mayContinue: { _ in true }
            ) == .failed)
            let afterOpen = try Data(contentsOf: originalURL)
            #expect(afterOpen == Data("old".utf8))
            #expect(FileManager.default.fileExists(atPath: originalURL.path + ".rv-restore") == false)

            #expect(descriptorSize(sized.fileDescriptor) == nil)
            #expect(copyOneXattrObservingClock(
                from: source.fileDescriptor,
                to: destination.fileDescriptor,
                name: name,
                chunkBytes: 64,
                trace: XattrCopyTrace(),
                mayContinue: { true }
            ) == false)
            #expect(readXattrWindow(
                source.fileDescriptor,
                name,
                offset: 0,
                length: value.count
            ) == nil)
            #expect(writeXattr(destination.fileDescriptor, name, value) == false)
        }

        #expect(posixMode(directory.path) == modeBefore)
        #expect(FileManager.default.fileExists(atPath: doomed.path))
        #expect(diskImageRmdirWithinCopyClock(doomed.path) == true)
        #expect(FileManager.default.fileExists(atPath: doomed.path) == false)
        #expect(diskImageChmodWithinCopyClock(directory.path, 0o700) == true)
        #expect(posixMode(directory.path) == 0o700)
        #expect(try Data(contentsOf: kept) == Data("stay".utf8))
        #expect(try Data(contentsOf: originalURL) == Data("old".utf8))
        #expect(readXattr(destination.fileDescriptor, name) == nil)
        #expect(readXattr(source.fileDescriptor, name) == value)
        #expect(descriptorSize(sized.fileDescriptor) == knownSize)
    }

    /// Establish and reattach open the mount through
    /// `diskImageOpenPathWithinCopyClock`. A positive copy budget enters
    /// `open` of a fifo with no writer. The waiter returns nil before
    /// `returnBound`. A bare `open` of that fifo stays inside the syscall
    /// until the writer at 1.5s, then returns a descriptor, not nil.
    /// Allowance 0 never enters `open` and returns in well under a tenth of
    /// a second, so it fails `elapsed > 0.1`.
    @Test func blockedMountOpenReturnsWhileTheSyscallIsInside() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-mount-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fifo = root.appendingPathComponent("mount")
        let created = fifo.path.withCString { mkfifo($0, 0o600) }
        try #require(created == 0)

        let release = DispatchSemaphore(value: 0)
        let fifoPath = fifo.path
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 1.5)
            let writer = fifoPath.withCString { open($0, O_WRONLY | O_NONBLOCK | O_CLOEXEC) }
            if writer >= 0 { close(writer) }
            release.signal()
        }
        defer { release.wait() }

        let budget: TimeInterval = 0.25
        let now = Date()
        let timeLeft = DiskImageCancelBudget.detachCap + budget
        let cancelledAt = now.addingTimeInterval(
            timeLeft - DiskImageCancelBudget.cancelledSequenceBudget
        )
        let flag = CooperativeLaunchStop.Flag()
        flag.noteCancel(now: cancelledAt)
        CooperativeLaunchStop.install(flag)
        defer { CooperativeLaunchStop.uninstall() }
        let allowance = diskImageTreeSyscallAllowance(
            deadline: CooperativeLaunchStop.cancelClock?.deadline
        )
        #expect(allowance != nil)
        let granted = allowance ?? 0
        #expect(granted > 0.1)
        #expect(granted < 1)

        let started = Date()
        let stopped = if case .stopped(.mayStillOpen) = diskImageOpenPathWithinCopyClock(fifo.path, O_RDONLY) {
            true
        } else {
            false
        }
        let elapsed = Date().timeIntervalSince(started)
        #expect(stopped)
        #expect(elapsed > granted / 2)
        #expect(elapsed < DiskImageCancelBudget.returnBound)

        // A writer lets the worker's `open` finish. Nobody waits for that
        // descriptor any more, so it is closed: the FIFO has no reader left,
        // and the next writer is refused.
        var refused = false
        for _ in 0..<400 where refused == false {
            let writer = open(fifo.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC)
            if writer >= 0 {
                close(writer)
                usleep(5_000)
            } else {
                refused = errno == ENXIO
            }
        }
        #expect(refused)
    }

    /// A finished failure carries its `errno`, and a clock that was already due
    /// started nothing. Only a stop during the call can still make the file.
    @Test func anOpenThatDidNotHappenSaysWhy() throws {
        func outcome(_ opened: consuming ClockedOpen) -> String {
            switch consume opened {
            case .opened: "opened"
            case .failed(let code): "failed \(code)"
            case .stopped(.notStarted): "not started"
            case .stopped(.mayStillOpen): "may still open"
            }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-clocked-open-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(folder >= 0)
        defer { close(folder) }
        let missing = root.appendingPathComponent("missing").path
        let create = O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC

        let opened = outcome(openatOutcomeWithinCopyClock(folder, "made", create, 0o600))
        let again = outcome(openatOutcomeWithinCopyClock(folder, "made", create, 0o600))
        let absent = outcome(diskImageOpenPathWithinCopyClock(missing, O_RDONLY | O_CLOEXEC))
        let noFolder = outcome(openatOutcomeWithinCopyClock(-1, "made", O_RDONLY | O_CLOEXEC))
        #expect(opened == "opened")
        #expect(again == "failed \(EEXIST)")
        #expect(absent == "failed \(ENOENT)")
        #expect(noFolder == "failed \(EIO)")

        let flag = CooperativeLaunchStop.Flag()
        flag.noteCancel(now: Date().addingTimeInterval(-DiskImageCancelBudget.cancelledSequenceBudget))
        CooperativeLaunchStop.install(flag)
        defer { CooperativeLaunchStop.uninstall() }
        let due = outcome(diskImageOpenPathWithinCopyClock(missing, create, 0o600))
        #expect(due == "not started")
        #expect(access(missing, F_OK) != 0)
    }

    /// `removeOwnedFile` uses this. `a35644a2` `lstat`s and `unlink`s on the
    /// caller with no clock, so a spent clock still deletes the file and
    /// returns success. A stop is not gone. A different inode is left in
    /// place. A missing path is success.
    @Test func stoppedRemoveOwnedRegularIsNotGone() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-owned-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let missing = root.appendingPathComponent("missing").path
        #expect(diskImageRemoveOwnedRegular(path: missing, device: 1, inode: 1))

        let directoryIdentity = try #require(lstatIdentity(root.path))
        #expect(diskImageRemoveOwnedRegular(
            path: root.path,
            device: directoryIdentity.device,
            inode: directoryIdentity.inode
        ))
        #expect(FileManager.default.fileExists(atPath: root.path))

        let kept = root.appendingPathComponent("kept")
        try Data("stay".utf8).write(to: kept)
        let keptIdentity = try #require(lstatIdentity(kept.path))
        #expect(diskImageRemoveOwnedRegular(
            path: kept.path,
            device: keptIdentity.device,
            inode: keptIdentity.inode &+ 1
        ))
        #expect(try Data(contentsOf: kept) == Data("stay".utf8))

        let doomed = root.appendingPathComponent("doomed")
        try Data("gone".utf8).write(to: doomed)
        let doomedIdentity = try #require(lstatIdentity(doomed.path))
        #expect(diskImageRemoveOwnedRegular(
            path: doomed.path,
            device: doomedIdentity.device,
            inode: doomedIdentity.inode
        ))
        #expect(FileManager.default.fileExists(atPath: doomed.path) == false)

        let held = root.appendingPathComponent("held")
        try Data("held".utf8).write(to: held)
        let heldIdentity = try #require(lstatIdentity(held.path))
        withSpentCopyClock {
            #expect(diskImageRemoveOwnedRegular(
                path: held.path,
                device: heldIdentity.device,
                inode: heldIdentity.inode
            ) == false)
        }
        #expect(try Data(contentsOf: held) == Data("held".utf8))
    }

    /// `8b691cad` unlinks the staged temp file on the caller after the copy
    /// clock has already stopped the read. A stop is not gone, so the file
    /// stays. The read is a pipe with no writer: allowance 0 would return
    /// before `open`. This budget is positive, and the call does not return
    /// until that read has been entered.
    @Test func clockStopLeavesTheStagedFile() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-stage-hold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let originalURL = root.appendingPathComponent("original")
        try Data("old".utf8).write(to: originalURL)
        let original = try FileHandle(forUpdating: originalURL)
        defer { try? original.close() }
        var pair: [Int32] = [-1, -1]
        let opened = pair.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return pipe(base)
        }
        try #require(opened == 0)
        defer {
            if pair[0] >= 0 { close(pair[0]) }
            if pair[1] >= 0 { close(pair[1]) }
        }
        withCopyBudget(0.25) {
            let allowance = diskImageTreeSyscallAllowance(
                deadline: CooperativeLaunchStop.cancelClock?.deadline
            )
            #expect((allowance ?? 0) > 0.1)
            #expect((allowance ?? 1) < 1)
            let granted = allowance ?? 0
            let started = Date()
            let outcome = replaceOriginalOnlyAfterStagedCopy(
                source: pair[0],
                original: original.fileDescriptor,
                originalPath: originalURL.path,
                stagedDirectory: root,
                mayContinue: { _ in true },
                copyXattr: { _, _ in true }
            )
            let elapsed = Date().timeIntervalSince(started)
            #expect(outcome.committed == false)
            #expect(outcome.reachedTruncate == false)
            #expect(elapsed > granted / 2)
            #expect(elapsed < DiskImageCancelBudget.returnBound)
        }
        if pair[1] >= 0 {
            close(pair[1])
            pair[1] = -1
        }
        // The staged file is staged under this test's own root, so the
        // listing can only ever name this test's file.
        let created = (try FileManager.default.contentsOfDirectory(atPath: root.path))
            .filter { $0.hasPrefix("rv-stage-") }
        #expect(created.isEmpty == false)
        for name in created {
            let url = root.appendingPathComponent(name)
            #expect(FileManager.default.fileExists(atPath: url.path))
            try? FileManager.default.removeItem(at: url)
        }
        #expect(try Data(contentsOf: originalURL) == Data("old".utf8))
    }

    /// `loadSnapshot` reads through this. `8b691cad` uses `Data(contentsOf:)`,
    /// which stays inside `open` until the writer at 1.5s and then returns
    /// bytes. A positive copy budget returns nil first. Allowance 0 does not
    /// enter `open`.
    @Test func blockedPathReadReturnsBeforeTheWriter() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-path-read-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let fifo = root.appendingPathComponent("snapshot")
        try #require(fifo.path.withCString { mkfifo($0, 0o600) } == 0)
        let release = DispatchSemaphore(value: 0)
        let fifoPath = fifo.path
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 1.5)
            let writer = fifoPath.withCString { open($0, O_WRONLY | O_NONBLOCK | O_CLOEXEC) }
            if writer >= 0 { close(writer) }
            release.signal()
        }
        defer { release.wait() }
        withCopyBudget(0.25) {
            let allowance = diskImageTreeSyscallAllowance(
                deadline: CooperativeLaunchStop.cancelClock?.deadline
            )
            #expect((allowance ?? 0) > 0.1)
            let granted = allowance ?? 0
            let started = Date()
            let bytes = diskImageReadWholeFileWithinCopyClock(fifo.path)
            let elapsed = Date().timeIntervalSince(started)
            #expect(bytes == nil)
            #expect(elapsed > granted / 2)
            #expect(elapsed < DiskImageCancelBudget.returnBound)
        }
        let writer = fifo.path.withCString { open($0, O_WRONLY | O_NONBLOCK | O_CLOEXEC) }
        if writer >= 0 { close(writer) }
    }

    /// After the copy budget is spent, the detach reserve is still on the
    /// cancel clock. Proving the mount is gone and unlinking the image use
    /// that reserve. A copy-clock `lstat` returns `.stopped` and must not
    /// be what restore uses, or a cancelled launch reports
    /// `workspaceInodeBoundaryFailed` after the volume is already down.
    @Test func detachProofRunsAfterTheCopyBudgetIsSpent() throws {
        #expect(DiskImageCancelBudget.returnBound == 8)
        #expect(DiskImageCancelBudget.detachCap == 5)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-detach-proof-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let present = root.appendingPathComponent("present")
        try Data("here".utf8).write(to: present)
        let missing = root.appendingPathComponent("missing").path
        let image = root.appendingPathComponent("image")
        try Data("img".utf8).write(to: image)

        try withCopyBudget(0) {
            let allowance = diskImageTreeSyscallAllowance(
                deadline: CooperativeLaunchStop.cancelClock?.deadline
            )
            #expect(allowance == 0)
            let full = CooperativeLaunchStop.cancelClock?.deadline?.timeIntervalSinceNow ?? 0
            #expect(full > 1)
            #expect(full <= DiskImageCancelBudget.detachCap + 0.05)

            if case .stopped = diskImageObservePath(present.path) {
            } else {
                Issue.record("copy-clock lstat must not start once the copy budget is spent")
            }
            #expect(diskImagePathExists(missing) == nil)
            #expect(diskImageUnlinkWithinCopyClock(image.path) == nil)
            #expect(FileManager.default.fileExists(atPath: image.path))

            guard case .value(let snapshot) = diskImageObservePathWithinCancelClock(present.path) else {
                Issue.record("detach proof must lstat during the detach reserve")
                return
            }
            let identity = try #require(lstatIdentity(present.path))
            #expect(snapshot.device == identity.device)
            #expect(snapshot.inode == identity.inode)
            #expect(diskImagePathExistsWithinCancelClock(missing) == false)
            #expect(diskImagePathExistsWithinCancelClock(present.path) == true)
            #expect(diskImageUnlinkWithinCancelClock(image.path) == true)
            #expect(FileManager.default.fileExists(atPath: image.path) == false)
        }
    }
}

private func withCopyBudget(_ budget: TimeInterval, _ body: () throws -> Void) rethrows {
    let now = Date()
    let timeLeft = DiskImageCancelBudget.detachCap + budget
    let cancelledAt = now.addingTimeInterval(
        timeLeft - DiskImageCancelBudget.cancelledSequenceBudget
    )
    let flag = CooperativeLaunchStop.Flag()
    flag.noteCancel(now: cancelledAt)
    CooperativeLaunchStop.install(flag)
    defer { CooperativeLaunchStop.uninstall() }
    try body()
}

private func withSpentCopyClock(_ body: () throws -> Void) rethrows {
    let flag = CooperativeLaunchStop.Flag()
    flag.noteCancel(now: Date().addingTimeInterval(-100))
    CooperativeLaunchStop.install(flag)
    defer { CooperativeLaunchStop.uninstall() }
    try body()
}

private func posixMode(_ path: String) -> mode_t? {
    var status = stat()
    guard path.withCString({ lstat($0, &status) == 0 }) else { return nil }
    return status.st_mode & 0o777
}

private func lstatIdentity(_ path: String) -> (device: UInt64, inode: UInt64)? {
    var status = stat()
    guard path.withCString({ lstat($0, &status) == 0 }) else { return nil }
    return (UInt64(status.st_dev), UInt64(status.st_ino))
}

private func assertXattrCopyStopsBeforeDetachReserve() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-xattr-real-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let sourceURL = root.appendingPathComponent("source")
    let destURL = root.appendingPathComponent("dest")
    _ = FileManager.default.createFile(atPath: sourceURL.path, contents: Data("src".utf8))
    _ = FileManager.default.createFile(atPath: destURL.path, contents: Data("dst".utf8))
    let source = try FileHandle(forUpdating: sourceURL)
    let destination = try FileHandle(forUpdating: destURL)
    defer {
        try? source.close()
        try? destination.close()
    }
    let name = "user.rv-fork"
    // Publish uses the 64KB window. The value fits in that window, so one
    // get returns all of it while the budget remains. The detach reserve
    // is read again immediately before the set. A smaller window that fails
    // with ERANGE is not this test.
    let value = [UInt8](repeating: 3, count: 3_000)
    let chunk = 64 * 1024
    let wrote = writeXattr(source.fileDescriptor, name, value)
    #expect(wrote)
    if wrote {
        let trace = XattrCopyTrace()
        var checks = 0
        var deadline: Date?
        let started = Date()
        let copied = copyOneXattrObservingClock(
            from: source.fileDescriptor,
            to: destination.fileDescriptor,
            name: name,
            chunkBytes: chunk,
            trace: trace
        ) {
            checks += 1
            if deadline == nil {
                deadline = Date().addingTimeInterval(DiskImageCancelBudget.detachCap + 0.25)
            }
            // The get's checks stay inside the budget. The check on the
            // set itself spends the detach reserve.
            if checks >= 4 {
                Thread.sleep(forTimeInterval: 0.35)
            }
            return DiskImageCancelBudget.copyMayContinue(deadline: deadline, now: Date())
        }
        #expect(copied == false)
        #expect(checks >= 4)
        #expect(trace.largestRead == value.count)
        #expect(trace.largestWrite == 0)
        let landed = readXattr(destination.fileDescriptor, name)?.count ?? 0
        #expect(landed == 0)
        #expect(landed < value.count)
        #expect(landed != value.count)
        #expect(Date().timeIntervalSince(started) < DiskImageCancelBudget.returnBound)
    }
    #if canImport(Darwin)
    let forkBytes = 192 * 1024
    let forkPayload = Data(repeating: 9, count: forkBytes)
    let forkPath = sourceURL.path + "/..namedfork/rsrc"
    let forkFD = forkPath.withCString { open($0, O_RDWR | O_CREAT | O_CLOEXEC, mode_t(0o600)) }
    #expect(forkFD >= 0)
    if forkFD >= 0 {
        defer { close(forkFD) }
        var offset = 0
        let raw = Array(forkPayload)
        while offset < raw.count {
            let wrote = raw.withUnsafeBytes { bytes -> Int in
                guard let base = bytes.baseAddress else { return -1 }
                return write(forkFD, base + offset, raw.count - offset)
            }
            if wrote <= 0 { break }
            offset += wrote
        }
        #expect(offset == forkBytes)
    }
    let forkTrace = XattrCopyTrace()
    let slice = 64 * 1024
    // The named fork is copied in slices, so a clock that is spent after
    // the first slice stops the copy there.
    let forkCopied = copyResourceForkObservingClock(
        from: source.fileDescriptor,
        to: destination.fileDescriptor,
        trace: forkTrace
    ) {
        namedForkByteCount(destURL.path) < slice
    }
    #expect(forkCopied == false)
    let forkLanded = namedForkByteCount(destURL.path)
    #expect(forkLanded > 0)
    #expect(forkLanded < forkBytes)
    #expect(forkTrace.forkBytesWritten > 0)
    #expect(forkTrace.forkBytesWritten < forkBytes)
    #endif
}

#if canImport(Darwin)
private func namedForkByteCount(_ path: String) -> Int {
    let fork = path + "/..namedfork/rsrc"
    let fd = fork.withCString { open($0, O_RDONLY | O_CLOEXEC) }
    if fd < 0 { return 0 }
    defer { close(fd) }
    return Int(descriptorSize(fd) ?? 0)
}
#endif

/// A directory on a different device from `base`. macOS attaches a small
/// disk image, because that runner cannot write `/dev/shm`. Linux uses a
/// writable mount that is already a different device, and only then the
/// tmpfs at `/dev/shm`.
private func crossDeviceRestoreDirectory(beside base: URL) throws -> (URL, () -> Void) {
    #if canImport(Darwin)
    return try attachedCrossDeviceVolume(beside: base)
    #else
    if let found = writableMountDifferentDevice(from: base) {
        return found
    }
    let shm = URL(fileURLWithPath: "/dev/shm", isDirectory: true)
        .appendingPathComponent("rv-restore-exdev-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: shm, withIntermediateDirectories: true)
    return (shm, { try? FileManager.default.removeItem(at: shm) })
    #endif
}

private func deviceNumber(_ path: String) -> UInt64? {
    var status = stat()
    guard path.withCString({ stat($0, &status) }) == 0 else { return nil }
    return UInt64(status.st_dev)
}

#if canImport(Darwin)
private func attachedCrossDeviceVolume(beside base: URL) throws -> (URL, () -> Void) {
    let root = base.appendingPathComponent("rv-exdev-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let image = root.appendingPathComponent("volume.dmg")
    let mount = root.appendingPathComponent("mnt")
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
    let created = commandStatus([
        "/usr/bin/hdiutil", "create", "-size", "8m", "-fs", "HFS+",
        "-volname", "rvexdev", "-type", "UDIF", "-quiet", image.path,
    ])
    guard created == 0 else {
        try? FileManager.default.removeItem(at: root)
        throw CocoaError(.fileWriteUnknown)
    }
    let attached = commandStatus([
        "/usr/bin/hdiutil", "attach", "-nobrowse", "-mountpoint", mount.path, "-quiet", image.path,
    ])
    guard attached == 0 else {
        try? FileManager.default.removeItem(at: root)
        throw CocoaError(.fileWriteUnknown)
    }
    return (mount, {
        _ = commandStatus(["/usr/bin/hdiutil", "detach", "-force", "-quiet", mount.path])
        try? FileManager.default.removeItem(at: root)
    })
}

private func commandStatus(_ arguments: [String]) -> Int32 {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: arguments[0])
    process.arguments = Array(arguments.dropFirst())
    let sink = Pipe()
    process.standardOutput = sink
    process.standardError = sink
    do {
        try process.run()
    } catch {
        return 1
    }
    process.waitUntilExit()
    return process.terminationStatus
}
#else
private func writableMountDifferentDevice(from base: URL) -> (URL, () -> Void)? {
    guard let baseDevice = deviceNumber(base.path) else { return nil }
    guard let text = try? String(contentsOfFile: "/proc/mounts", encoding: .utf8) else { return nil }
    var points: [String] = []
    for line in text.split(separator: "\n") {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 2 else { continue }
        let point = String(fields[1]).replacingOccurrences(of: "\\040", with: " ")
        if point == "/dev/shm" || point.hasPrefix("/dev/shm/") { continue }
        points.append(point)
    }
    for point in points {
        guard let device = deviceNumber(point), device != baseDevice else { continue }
        let url = URL(fileURLWithPath: point, isDirectory: true)
            .appendingPathComponent("rv-restore-exdev-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return (url, { try? FileManager.default.removeItem(at: url) })
        } catch {
            continue
        }
    }
    return nil
}
#endif
