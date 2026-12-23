#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Synchronization
import enum RVDomain.PathText

/// What a preempted diskimage helper may have left behind. Create images
/// are unlinked. An attach is detached and a mount is unmounted before
/// the serialization lock is released. A preempted `umount` or `hdiutil
/// detach` has no follow-up helper: the cancelled caller is that helper,
/// and starting another one would stack a second copy on diskimagesd.
enum PreemptedDiskHelperCleanup: Equatable, Sendable {
    case unlinkSparseImage(String)
    case detachImage(String)
    case unmount(String)
    case none

    static func plan(arguments: [String]) -> PreemptedDiskHelperCleanup {
        guard let executable = arguments.first, arguments.count >= 2 else { return .none }
        switch executable {
        case "/usr/bin/hdiutil":
            let image = arguments[arguments.count - 1]
            guard diskImageIsWorkspaceImage(image) else { return .none }
            switch arguments[1] {
            case "create":
                return .unlinkSparseImage(image)
            case "attach":
                return .detachImage(image)
            default:
                return .none
            }
        case "/sbin/mount_hfs":
            guard let mountPoint = arguments.last, mountPoint.hasPrefix("/") else { return .none }
            return .unmount(mountPoint)
        default:
            return .none
        }
    }

    /// The image or mount point whose disk this helper could publish.
    var publishedPath: String? {
        switch self {
        case .unlinkSparseImage(let path), .detachImage(let path), .unmount(let path): path
        case .none: nil
        }
    }

    /// Helper to run before the lock is released. Unlink is not a helper.
    /// A detached image has no static argv: `hdiutil detach` takes a
    /// devname or mount point, never the image path, so the execution
    /// site must resolve the device (attach plist or `hdiutil info`)
    /// and use `DiskImageCancelBudget.detachArguments(device:)`.
    var followUpArguments: [String]? {
        switch self {
        case .none, .unlinkSparseImage, .detachImage:
            return nil
        case .unmount(let mountPoint):
            return ["/sbin/umount", "-f", mountPoint]
        }
    }
}

/// `hdiutil detach` exited busy. The disk is still published. That is not
/// cleanup success, and it is not "nothing was attached".
func diskImageDetachIsBusy(status: Int32, timedOut: Bool, output: String) -> Bool {
    if status == 0 && timedOut == false { return false }
    let text = output.lowercased()
    return text.contains("resource busy") || text.contains("busy")
}

/// A reaped attach or mount that timed out can already have published a
/// disk. Detach it before the lock drops. A helper that is still alive is
/// not detached here: it can still publish.
func diskImageMustDetachBeforeUnlock(
    cleanup: PreemptedDiskHelperCleanup,
    helperStillAlive: Bool,
    preempted: Bool,
    timedOut: Bool,
    status: Int32
) -> Bool {
    switch cleanup {
    case .none:
        return false
    case .unlinkSparseImage:
        return false
    case .detachImage, .unmount:
        if helperStillAlive { return false }
        return preempted || timedOut || status != 0
    }
}

/// The image file is the path a later detach uses. Remove it only after
/// `hdiutil detach` exits 0. A skipped or failed detach leaves the file.
func diskImageMayRemoveImage(detachSucceeded: Bool) -> Bool {
    detachSucceeded
}

/// Preempt cleanup may touch only the image or mount the preempted helper
/// itself was using. A `/dev/diskN` or another workspace path is not that
/// image: detaching it would take down a volume some other caller still owns.
func diskImageCleanupConfinedToCaller(_ plan: PreemptedDiskHelperCleanup) -> Bool {
    switch plan {
    case .none:
        return true
    case .unlinkSparseImage(let path), .detachImage(let path):
        return diskImageIsWorkspaceImage(path)
    case .unmount(let mount):
        return mount.hasPrefix("/") && mount.contains("\0") == false
    }
}

/// How long the publication recheck may sleep or run `hdiutil info` without
/// pushing a cancelled waiter past the cancel clock. A nil deadline is the
/// full budget. `returnBound` and `detachCap` are not raised.
func diskImageRecheckAllowance(
    budget: TimeInterval,
    cancelDeadline: Date?,
    now: Date
) -> TimeInterval {
    let capped = max(0, budget)
    guard let cancelDeadline else { return capped }
    return min(capped, max(0, cancelDeadline.timeIntervalSince(now)))
}

/// `stat` failure is not absence. Only `ENOENT` means the sparseimage is
/// gone. `EIO` and `ESTALE` leave the hold, because the file can still exist.
func diskImageSparseFileIsDefinitivelyGone(_ path: String) -> Bool {
    var status = stat()
    if path.withCString({ stat($0, &status) }) == 0 { return false }
    return errno == ENOENT
}

/// Stat proof nothing is mounted at `path`: it is missing (`ENOENT`
/// only), or it shares its parent's device, so it is the plain
/// directory before `mount_hfs` or after `umount`. A mounted volume
/// has its own device. Any other stat failure is not proof.
func diskImageMountIsNotMounted(_ path: String) -> Bool {
    var here = stat()
    if path.withCString({ stat($0, &here) }) != 0 {
        return errno == ENOENT
    }
    let parent = PathText.deletingLastComponent(path)
    guard parent.isEmpty == false else { return false }
    var up = stat()
    guard parent.withCString({ stat($0, &up) }) == 0 else { return false }
    return here.st_dev == up.st_dev
}

/// The cancel clock the publication stat must stop on. A nil local deadline
/// still sees the shared clock `Flag.cancel()` armed. Both nil is a
/// non-cancelled acquire.
func diskImageRecheckStatDeadline(local: Date?, shared: Date?) -> Date? {
    switch (local, shared) {
    case let (local?, shared?):
        return min(local, shared)
    case let (local?, nil):
        return local
    case let (nil, shared?):
        return shared
    case (nil, nil):
        return nil
    }
}

enum DiskImageRecheckStatBudget: Equatable {
    /// Not cancelled. The stat is not clipped to a cancel clock.
    case uncancelled
    /// Time left on the cancel clock. Stop waiting when it is gone.
    case limited(TimeInterval)
    /// The clock is already due. Do not stat and do not clear.
    case skip
}

/// How long the publication stat may block. This is not a sample taken
/// only before the call: a stat that is still inside diskimagesd stops
/// at the end of `.limited`. `returnBound` and `detachCap` are not raised.
func diskImageRecheckStatBudget(cancelDeadline: Date?, now: Date) -> DiskImageRecheckStatBudget {
    guard let cancelDeadline else { return .uncancelled }
    let left = cancelDeadline.timeIntervalSince(now)
    if left <= 0 { return .skip }
    return .limited(left)
}

func diskImageRecheckMayStat(
    cancelDeadline: Date?,
    sharedCancelDeadline: Date? = nil,
    now: Date
) -> Bool {
    switch diskImageRecheckStatBudget(
        cancelDeadline: diskImageRecheckStatDeadline(
            local: cancelDeadline,
            shared: sharedCancelDeadline
        ),
        now: now
    ) {
    case .skip:
        return false
    case .uncancelled, .limited:
        return true
    }
}

/// The shared clock `Flag.cancel()` armed on this thread. A nil result is a
/// non-cancelled acquire. Polling this during a syscall is what stops the
/// call when cancel arms after the syscall has already started.
func diskImageLiveCancelDeadline(now: Date = Date()) -> Date? {
    if blockingWorkIsCancelled() {
        CooperativeLaunchStop.noteCancel(now: now)
    }
    return CooperativeLaunchStop.cancelClock?.deadline
}

/// When a blocking call must return. A live deadline that appears after the
/// call started still counts. `nil` means keep waiting.
func diskImageWaitStop(
    started: Date,
    allowance: TimeInterval?,
    liveDeadline: Date?
) -> Date? {
    let fromAllowance = allowance.map { started.addingTimeInterval($0) }
    switch (fromAllowance, liveDeadline) {
    case let (allowanceEnd?, live?):
        return min(allowanceEnd, live)
    case let (allowanceEnd?, nil):
        return allowanceEnd
    case let (nil, live?):
        return live
    case (nil, nil):
        return nil
    }
}

/// `hdiutil info` before a detach or in a recheck. The 1s cap is not the budget when the
/// shared cancel clock is sooner than the 45s slice. Zero does not start
/// the helper.
func diskImageListedInfoBudget(
    sliceDeadline: Date,
    localDeadline: Date?,
    sharedDeadline: Date?,
    now: Date = Date(),
    cap: TimeInterval = 1
) -> TimeInterval {
    let sliceLeft = max(0, sliceDeadline.timeIntervalSince(now))
    let cancelEnd = diskImageRecheckStatDeadline(local: localDeadline, shared: sharedDeadline)
    guard let cancelEnd else { return min(max(0, cap), sliceLeft) }
    let cancelLeft = max(0, cancelEnd.timeIntervalSince(now))
    return min(max(0, cap), sliceLeft, cancelLeft)
}

/// How long one tree-copy syscall may block. `nil` means no clock is armed.
/// Zero means the detach reserve is all that is left, so the call must not
/// start. The stop is before `returnBound`.
func diskImageTreeSyscallAllowance(deadline: Date?, now: Date = Date()) -> TimeInterval? {
    guard let deadline else { return nil }
    return DiskImageCancelBudget.copyBudget(timeLeft: deadline.timeIntervalSince(now)) ?? 0
}

/// Absolute stop for a tree syscall, reserving `detachCap`. `nil` means no
/// clock. A due copy budget returns `now` so the waiter does not stay in
/// the syscall.
func diskImageTreeCopyStop(deadline: Date?, now: Date = Date()) -> Date? {
    guard let deadline else { return nil }
    let budget = DiskImageCancelBudget.copyBudget(timeLeft: deadline.timeIntervalSince(now)) ?? 0
    if budget <= 0 { return now }
    return now.addingTimeInterval(budget)
}

/// `statfs` before `umount` uses the same cancel clock as the publication
/// stat. `.skip` does not call `statfs`. `.uncancelled` still calls it and
/// watches the shared clock while the call is in progress.
func diskImageMountStatAllowance(sharedDeadline: Date?, now: Date) -> DiskImageRecheckStatBudget {
    diskImageRecheckStatBudget(
        cancelDeadline: diskImageRecheckStatDeadline(local: nil, shared: sharedDeadline),
        now: now
    )
}

/// `fcopyfile` returns 0 after `COPYFILE_QUIT`. That is not a copied attribute.
func fcopyfileAttributeCopySucceeded(toolStatus: Int32, statusQuit: Bool) -> Bool {
    statusQuit == false && toolStatus == 0
}

/// The 45-second slice starts once, when this waiter takes the lock. A
/// later poll does not move that end. While a peer still holds the lock
/// the slice stays unarmed, so queue time is not the boundary.
func diskImageAcquireSliceDeadline(
    armed: Date?,
    now: Date,
    slice: TimeInterval,
    peerHoldsLock: Bool
) -> Date? {
    if peerHoldsLock { return armed }
    if let armed { return armed }
    return now.addingTimeInterval(slice)
}

/// A non-cancelled establish that is only waiting on a peer does not fail
/// on the 45-second slice. That wait stops at `peerAcquireWait` (120s),
/// which is shorter than the 30-minute job cap. A waiter that holds the
/// lock still stops when its own 45-second slice is spent.
func diskImagePeerWaitFailsBoundary(
    peerHoldsLock: Bool,
    acquireSliceSpent: Bool,
    peerWaitSpent: Bool = false
) -> Bool {
    if peerHoldsLock { return peerWaitSpent }
    return acquireSliceSpent
}

func diskImageLockWaitIsExpired(
    cancelled: Bool,
    cancelClockSpent: Bool,
    acquireSliceSpent: Bool = false
) -> Bool {
    if cancelled { return cancelClockSpent }
    return acquireSliceSpent
}

/// The next helper may start when nothing is published, or when this call
/// is the umount / detach a cancelled peer needs. Attach, create, and
/// `mount_hfs` wait until the hold drops.
func diskImageMayStartHelper(publicationHeld: Bool, arguments: [String]) -> Bool {
    if publicationHeld == false { return true }
    switch PreemptedDiskHelperCleanup.plan(arguments: arguments) {
    case .none:
        return true
    case .unlinkSparseImage, .detachImage, .unmount:
        return false
    }
}

/// Where a tree copy consults the one cancel clock. Bytes and xattrs share
/// it. A false xattr check must not call the xattr copy.
enum CopyClockPoint: Equatable, Sendable {
    case bytes
    case xattr
}

/// What `watchSeatbeltProcess` reports. `.cancelled` is only a dead leader.
/// A leader that is still alive at the end of the budget is not a finished
/// cancel and is not a lifetime miss. A real lifetime miss, with cancel
/// unset, stays a lifetime failure.
enum SeatbeltWatchDisposition: Equatable, Sendable {
    case cancelled
    case leaderStillAlive
    case lifetimeBoundaryFailed
    case proceed
}

func seatbeltWatchDisposition(cancelled: Bool, leaderDead: Bool) -> SeatbeltWatchDisposition {
    if cancelled && leaderDead == false { return .leaderStillAlive }
    if cancelled { return .cancelled }
    if leaderDead == false { return .lifetimeBoundaryFailed }
    return .proceed
}

/// Shared end for one cancelled teardown. The first `arm` wins. Later
/// helpers and the mutex wait consume what is left. Not armed until
/// cancellation is visible, so a non-cancel helper keeps its own deadline.
/// The end is monotonic: a wall-clock step during teardown must not
/// stretch the stop past `returnBound` or abort it early. `deadline`
/// is re-derived from that end on every read, so `Date`-based
/// consumers still observe the monotonic remainder.
final class DiskImageCancelClock: @unchecked Sendable {
    private let state = Mutex<ContinuousClock.Instant?>(nil)
    private let base = ContinuousClock()

    /// First call wins. `spentSinceCancel` shortens that end so a helper
    /// that already ran after the flag does not grant the next helper a
    /// fresh 7.75s on top of that time. `now` is the wall instant cancel
    /// was requested; only the elapsed interval at arm time is taken
    /// from it, never the absolute end.
    func arm(now: Date = Date(), spentSinceCancel: TimeInterval = 0) {
        state.withLock { end in
            if end == nil {
                let elapsed = max(0, Date().timeIntervalSince(now))
                let budget = DiskImageCancelBudget.sequenceRemaining(
                    spentSinceCancel: spentSinceCancel + elapsed
                )
                end = base.now.advanced(by: .seconds(budget))
            }
        }
    }

    private var monotonicRemaining: TimeInterval? {
        state.withLock { end in
            guard let end else { return nil }
            let left = base.now.duration(to: end)
            return max(
                0,
                TimeInterval(left.components.seconds)
                    + TimeInterval(left.components.attoseconds) / 1e18
            )
        }
    }

    var deadline: Date? {
        monotonicRemaining.map { Date().addingTimeInterval($0) }
    }

    var remaining: TimeInterval {
        monotonicRemaining ?? 0
    }
}
