#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore
import Synchronization

/// How quickly a stop that arms during a call (the shared cancel clock
/// has no wake-up of its own) is noticed. Completion wakes the waiter at
/// once; this only bounds the wait for a stop that arrives mid-call.
private let diskImageLiveStopRecheck: TimeInterval = 0.005

/// Wait for one blocking call. `nil` allowance is the non-cancelled path:
/// the call still runs off the caller, and a shared clock that arms during
/// it makes this return. A positive allowance returns nil once that time is
/// gone. `stat`, `statfs`, `fstatat`, `mkdir`, `readdir`, `read`, and
/// `write` blocked on a vnode lock do not fail with `EINTR`, so this does
/// not wait for the call to return. The caller is back by the stop. The
/// worker may still be inside the call; it is quarantined, not joined.
/// Zero does not start the call. A pool already holding its cap of
/// wedged workers starts nothing and returns nil (fail closed).
func diskImageWaitForStat(
    allowance: TimeInterval?,
    liveDeadline: @escaping @Sendable () -> Date? = { diskImageLiveCancelDeadline() },
    pool: DiskImageSyscallPool = .shared,
    stat: @escaping @Sendable () -> Bool
) -> Bool? {
    if let allowance, allowance <= 0 { return nil }
    let started = Date()
    guard let call = pool.submit(stat) else { return nil }
    return pool.wait(for: call, recheck: diskImageLiveStopRecheck) {
        diskImageWaitStop(started: started, allowance: allowance, liveDeadline: liveDeadline())
    }
}

/// `diskImageWaitForStat` on a duplicate of `fd` taken here, on the caller.
/// A worker that duplicated `fd` itself could start after the caller
/// stopped waiting and closed it, then act on whatever reused that number.
/// `body` borrows the copy; the worker closes it when `body` returns, also
/// long after the caller stopped waiting. A failed duplicate is a finished
/// failure; zero allowance takes no duplicate and starts nothing.
func diskImageWaitForStat(
    duplicating fd: Int32,
    allowance: TimeInterval?,
    liveDeadline: @escaping @Sendable () -> Date? = { diskImageLiveCancelDeadline() },
    pool: DiskImageSyscallPool = .shared,
    _ body: @escaping @Sendable (Int32) -> Bool
) -> Bool? {
    if let allowance, allowance <= 0 { return nil }
    let copy = diskImageDuplicateDescriptor(fd)
    guard copy >= 0 else { return false }
    let started = Date()
    // A refused call never reaches `body`, so the copy is still ours.
    let work: @Sendable () -> Bool = {
        guard let copy = OwnedDescriptor(copy) else { return false }
        return body(copy.raw)
    }
    guard let call = pool.submit(work) else {
        _ = OwnedDescriptor(copy)
        return nil
    }
    return pool.wait(for: call, recheck: diskImageLiveStopRecheck) {
        diskImageWaitStop(started: started, allowance: allowance, liveDeadline: liveDeadline())
    }
}

/// Tree and publish syscalls use the copy budget, which reserves `detachCap`.
/// `nil` means the call did not finish before that stop.
func diskImagePerformWithinCopyClock(_ body: @escaping @Sendable () -> Bool) -> Bool? {
    diskImageWaitForStat(
        allowance: diskImageCopyClockAllowance(),
        liveDeadline: diskImageCopyClockLiveStop,
        stat: body
    )
}

/// `diskImagePerformWithinCopyClock` on a caller-side duplicate of `fd`;
/// see `diskImageWaitForStat(duplicating:)`. `body` borrows the copy.
func diskImagePerformWithinCopyClock(
    duplicating fd: Int32,
    _ body: @escaping @Sendable (Int32) -> Bool
) -> Bool? {
    diskImageWaitForStat(
        duplicating: fd,
        allowance: diskImageCopyClockAllowance(),
        liveDeadline: diskImageCopyClockLiveStop,
        body
    )
}

private func diskImageCopyClockAllowance() -> TimeInterval? {
    diskImageTreeSyscallAllowance(deadline: CooperativeLaunchStop.cancelClock?.deadline)
}

@Sendable private func diskImageCopyClockLiveStop() -> Date? {
    diskImageTreeCopyStop(deadline: diskImageLiveCancelDeadline(), now: Date())
}

/// Cancel-clock compositions on the clock owner's interface. Call sites
/// used to restate the local/shared/fallback chain, arm-with-spent, and
/// spent-bounded waits; the owner now spells each once so a fix lands at
/// one seam. First-arm-wins and the pure `DiskImageCancelBudget` math are
/// unchanged.
extension CooperativeLaunchStop {
    /// The stop that governs a call: the caller's local clock, then the
    /// shared clock armed at cancel, then `fallback`.
    static func effectiveDeadline(
        local: DiskImageCancelClock?,
        fallback: Date? = nil
    ) -> Date? {
        local?.deadline ?? cancelClock?.deadline ?? fallback
    }

    /// `DiskImageCancelBudget.boundedWait` with spent read from the
    /// owner, so leader-reap and session-death waits share the one clock.
    static func boundedWaitSinceCancel(cap: TimeInterval) -> TimeInterval {
        DiskImageCancelBudget.boundedWait(
            spentSinceCancel: spentSinceCancel(),
            cap: cap
        )
    }
}

extension DiskImageCancelClock {
    /// Arms with the owner's spent-since-cancel. First arm wins, so a
    /// caller need not guard on `deadline == nil`.
    func armWithSpentSinceCancel() {
        arm(spentSinceCancel: CooperativeLaunchStop.spentSinceCancel())
    }

    /// Arms only when blocking work is already cancelled.
    func armIfWorkCancelled() {
        if blockingWorkIsCancelled() { armWithSpentSinceCancel() }
    }
}

/// A proof or image unlink after detach. The copy budget may already be
/// zero; the detach reserve is what this call is for. It stops at the
/// cancel clock, not `detachCap` earlier. Zero remaining does not start
/// the call. No clock waits for the syscall, same as the copy helper.
func diskImagePerformWithinCancelClock(_ body: @escaping @Sendable () -> Bool) -> Bool? {
    let allowance: TimeInterval?
    if let deadline = CooperativeLaunchStop.cancelClock?.deadline {
        allowance = max(0, deadline.timeIntervalSinceNow)
    } else {
        allowance = nil
    }
    return diskImageWaitForStat(
        allowance: allowance,
        stat: body
    )
}

/// The value one pooled call produced. The worker stores it before the
/// pool marks the call finished, so a caller that saw the call finish
/// reads it. A caller whose clock stopped first abandons the slot; a value
/// stored before or after that goes to `abandoned` and is never read.
///
/// This replaces the `final class Box: @unchecked Sendable` out-parameters
/// the Bool-only clock helpers used to need (stage C1 of
/// docs/plans/concurrency-json-plan.md).
final class DiskImageResultSlot<Value: Sendable>: Sendable {
    private enum Phase {
        case empty
        case stored(Value)
        case taken
        case abandoned
    }

    private let phase = Mutex(Phase.empty)
    private let abandoned: @Sendable (Value) -> Void

    init(abandoned: @escaping @Sendable (Value) -> Void = { _ in }) {
        self.abandoned = abandoned
    }

    /// Worker side. A value that arrives after `abandon` goes to `abandoned`.
    func store(_ value: Value) {
        let late = phase.withLock { phase -> Bool in
            if case .abandoned = phase { return true }
            phase = .stored(value)
            return false
        }
        if late { abandoned(value) }
    }

    /// Caller side, after the call finished. Nil when the body never ran.
    func take() -> Value? {
        phase.withLock { phase -> Value? in
            guard case .stored(let value) = phase else { return nil }
            phase = .taken
            return value
        }
    }

    /// Caller side, after its clock stopped. No later `take` returns a value.
    /// A value the worker stored just before the stop is handed to
    /// `abandoned` off the caller, so a stopped caller never runs a cleanup
    /// syscall (such as `close`) after its clock.
    func abandon() {
        let stored = phase.withLock { phase -> Value? in
            defer { phase = .abandoned }
            if case .stored(let value) = phase { return value }
            return nil
        }
        if let stored {
            let hook = abandoned
            // A labeled serial queue is overcommit: it gets a thread even
            // when the global pool is saturated by blocked workers.
            diskImageAbandonedQueue.async { hook(stored) }
        }
    }
}

/// Cleanup for values that arrive just as a caller's clock stops.
private let diskImageAbandonedQueue = DispatchQueue(label: "rv.disk-syscall.abandoned")

/// Runs `body` through one of the Bool clock helpers and hands back its
/// value. `nil` is a stop (or a refused or never-started call), never a
/// finished result.
func diskImageValue<Value: Sendable>(
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    perform: (@escaping @Sendable () -> Bool) -> Bool?,
    _ body: @escaping @Sendable () -> Value
) -> Value? {
    let slot = DiskImageResultSlot<Value>(abandoned: abandoned)
    let finished = perform {
        slot.store(body())
        return true
    }
    guard finished != nil else {
        slot.abandon()
        return nil
    }
    return slot.take()
}

/// `diskImagePerformWithinCopyClock` for a call that produces a value.
/// `nil` is the copy clock, not a finished failure.
func diskImageValueWithinCopyClock<Value: Sendable>(
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    _ body: @escaping @Sendable () -> Value
) -> Value? {
    diskImageValue(abandoned: abandoned, perform: diskImagePerformWithinCopyClock, body)
}

/// `diskImagePerformWithinCancelClock` for a call that produces a value.
func diskImageValueWithinCancelClock<Value: Sendable>(
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    _ body: @escaping @Sendable () -> Value
) -> Value? {
    diskImageValue(abandoned: abandoned, perform: diskImagePerformWithinCancelClock, body)
}

/// `diskImagePerformWithinCopyClock(duplicating:)` for a call that produces
/// a value. `body` borrows the copy. `nil` is the copy clock.
/// A failed duplicate never runs `body`; it returns `duplicateFailed`, which
/// is `nil` unless the caller tells a finished failure from a stop.
func diskImageValueWithinCopyClock<Value: Sendable>(
    duplicating fd: Int32,
    duplicateFailed: Value? = nil,
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    _ body: @escaping @Sendable (Int32) -> Value
) -> Value? {
    diskImageValue(
        duplicateFailed: duplicateFailed,
        abandoned: abandoned,
        performDuplicating: { diskImagePerformWithinCopyClock(duplicating: fd, $0) },
        body
    )
}

/// `diskImageValue` for the duplicating helpers (`diskImageWaitForStat(duplicating:)`
/// and its clock wrappers): `perform` takes the caller-side duplicate, and a
/// failed duplicate (a finished `false` that never ran `body`) returns
/// `duplicateFailed`.
func diskImageValue<Value: Sendable>(
    duplicateFailed: Value? = nil,
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    performDuplicating perform: (@escaping @Sendable (Int32) -> Bool) -> Bool?,
    _ body: @escaping @Sendable (Int32) -> Value
) -> Value? {
    let slot = DiskImageResultSlot<Value>(abandoned: abandoned)
    let finished = perform { copy in
        slot.store(body(copy))
        return true
    }
    switch finished {
    case nil:
        slot.abandon()
        return nil
    case false?:
        return duplicateFailed
    case true?:
        return slot.take()
    }
}

/// Duplicates `fd` at or above 256 so a worker thread does not take a low
/// number the spawn floor still probes. `dup` would reuse the descriptor
/// `relocateDescriptor` just closed.
func diskImageDuplicateDescriptor(_ fd: Int32) -> Int32 {
    fcntl(fd, F_DUPFD_CLOEXEC, 256)
}

struct DiskImagePathSnapshot {
    var device: UInt64
    var inode: UInt64
    var mode: mode_t
}

/// `lstat` of one path. `.stopped` means the copy clock returned before the
/// call finished. `.missing` is a finished failure. A stopped read is not
/// evidence the path is gone.
enum DiskImagePathObservation {
    case value(DiskImagePathSnapshot)
    case missing
    case stopped
}

func diskImageObservePath(_ path: String) -> DiskImagePathObservation {
    diskImageObservePath(path, perform: diskImagePerformWithinCopyClock)
}

/// Post-detach identity check. A copy budget of zero must not skip this
/// `lstat`: the detach reserve is still on the cancel clock. `.stopped`
/// is still not proof the mount is gone.
func diskImageObservePathWithinCancelClock(_ path: String) -> DiskImagePathObservation {
    diskImageObservePath(path, perform: diskImagePerformWithinCancelClock)
}

private func diskImageObservePath(
    _ path: String,
    perform: (@escaping @Sendable () -> Bool) -> Bool?
) -> DiskImagePathObservation {
    let observed = diskImageValue(perform: perform) { () -> DiskImagePathObservation in
        var status = stat()
        guard path.withCString({ lstat($0, &status) }) == 0 else { return .missing }
        return .value(
            DiskImagePathSnapshot(
                device: UInt64(status.st_dev),
                inode: UInt64(status.st_ino),
                mode: status.st_mode
            )
        )
    }
    return observed ?? .stopped
}

/// `stat` (follows symlinks), for the directory check `fileExists` used to
/// make on the caller. A stopped call is not "missing".
enum DiskImageDirectoryPresence {
    case directory
    case notDirectory
    case missing
    case stopped
}

func diskImageDirectoryPresence(_ path: String) -> DiskImageDirectoryPresence {
    diskImageDirectoryPresence(path, perform: diskImagePerformWithinCopyClock)
}

func diskImageDirectoryPresenceWithinCancelClock(_ path: String) -> DiskImageDirectoryPresence {
    diskImageDirectoryPresence(path, perform: diskImagePerformWithinCancelClock)
}

private func diskImageDirectoryPresence(
    _ path: String,
    perform: (@escaping @Sendable () -> Bool) -> Bool?
) -> DiskImageDirectoryPresence {
    let presence = diskImageValue(perform: perform) { () -> DiskImageDirectoryPresence in
        var status = stat()
        guard path.withCString({ stat($0, &status) }) == 0 else { return .missing }
        return (status.st_mode & S_IFMT) == S_IFDIR ? .directory : .notDirectory
    }
    return presence ?? .stopped
}

/// What became of an `open` on the copy clock.
enum ClockedOpen: ~Copyable {
    case opened(OwnedDescriptor)
    /// The call finished without a descriptor, for this `errno`.
    case failed(Int32)
    case stopped(ClockStop)

    enum ClockStop {
        /// The clock was already due, so nothing is in flight.
        case notStarted
        /// The clock stopped the wait. The worker can still be inside the
        /// call: with `O_CREAT` the file can still appear, so the caller
        /// must not unlink the path or act as if it were free.
        case mayStillOpen
    }

    /// For a caller that treats every way of not opening alike.
    consuming func descriptor() -> OwnedDescriptor? {
        switch consume self {
        case .opened(let descriptor): return descriptor
        case .failed: return nil
        case .stopped: return nil
        }
    }
}

/// One `open` on the copy clock. `perform` starts it and passes on `late`,
/// which closes a descriptor that arrives after the clock stopped.
private func clockedOpen(
    _ perform: (_ late: @escaping @Sendable (Result<Int32, OpenFailure>) -> Void) -> Result<Int32, OpenFailure>?
) -> ClockedOpen {
    let allowance = diskImageCopyClockAllowance()
    if let allowance, allowance <= 0 { return .stopped(.notStarted) }
    let finished = perform { late in
        if case .success(let descriptor) = late { _ = OwnedDescriptor(descriptor) }
    }
    switch finished {
    case nil: return .stopped(.mayStillOpen)
    case .failure(let failure)?: return .failed(failure.code)
    case .success(let raw)?:
        guard let descriptor = OwnedDescriptor(raw) else { return .failed(EIO) }
        return .opened(descriptor)
    }
}

private struct OpenFailure: Error {
    var code: Int32

    /// The result of an `open`, read before anything else sets `errno`.
    static func result(_ descriptor: Int32) -> Result<Int32, OpenFailure> {
        descriptor >= 0 ? .success(descriptor) : .failure(OpenFailure(code: errno == 0 ? EIO : errno))
    }
}

func diskImageOpenPathWithinCopyClock(
    _ path: String,
    _ flags: Int32,
    _ mode: mode_t = 0
) -> ClockedOpen {
    clockedOpen { late in
        diskImageValueWithinCopyClock(abandoned: late) {
            OpenFailure.result(path.withCString { open($0, flags, mode) })
        }
    }
}

/// `openat` below `directory`. A failed duplicate of it is `.failed(EIO)`.
func openatOutcomeWithinCopyClock(
    _ directory: Int32,
    _ name: String,
    _ flags: Int32,
    _ mode: mode_t = 0
) -> ClockedOpen {
    clockedOpen { late in
        diskImageValueWithinCopyClock(
            duplicating: directory, duplicateFailed: .failure(OpenFailure(code: EIO)), abandoned: late
        ) { copy in
            OpenFailure.result(name.withCString { openat(copy, $0, flags, mode) })
        }
    }
}

func openatWithinCopyClock(
    _ directory: Int32,
    _ name: String,
    _ flags: Int32,
    _ mode: mode_t = 0
) -> OwnedDescriptor? {
    openatOutcomeWithinCopyClock(directory, name, flags, mode).descriptor()
}

/// `ftruncate` on a duplicate of `fd`. The duplicate shares the open file
/// description, so the caller's offset and size change with it. A clock
/// stop returns nil and does not close the duplicate out from under the
/// call: the parked worker can still truncate afterwards, so nil must be
/// treated as "may have truncated", never as a finished failure.
func diskImageFtruncateWithinCopyClock(_ fd: Int32, _ length: off_t) -> Bool? {
    diskImagePerformWithinCopyClock(duplicating: fd) { copy in
        ftruncate(copy, length) == 0
    }
}

/// `chmod` off the caller. `nil` is the copy clock: the mode is unchanged
/// because the call did not start, or had not finished. `false` is a
/// finished failure.
func diskImageChmodWithinCopyClock(_ path: String, _ mode: mode_t) -> Bool? {
    let target = path
    return diskImagePerformWithinCopyClock {
        target.withCString { chmod($0, mode) == 0 }
    }
}

/// `rmdir` off the caller. `nil` means the directory is still there as far
/// as this thread knows: the clock returned first.
func diskImageRmdirWithinCopyClock(_ path: String) -> Bool? {
    let target = path
    return diskImagePerformWithinCopyClock {
        target.withCString { rmdir($0) == 0 }
    }
}

/// `mkdir` off the caller. `nil` means this thread does not know whether
/// the directory was created: the clock returned first, so the caller must
/// not rename another tree onto that path.
func diskImageMkdirWithinCopyClock(_ path: String, _ mode: mode_t) -> Bool? {
    let target = path
    return diskImagePerformWithinCopyClock {
        target.withCString { mkdir($0, mode) == 0 }
    }
}

/// `fileExists` off the caller. `nil` is the copy clock, not a missing path.
func diskImagePathExists(_ path: String) -> Bool? {
    diskImagePathExists(diskImageDirectoryPresence(path))
}

/// Existence after detach. Uses the cancel clock, including the detach
/// reserve the copy budget has already given up.
func diskImagePathExistsWithinCancelClock(_ path: String) -> Bool? {
    diskImagePathExists(diskImageDirectoryPresenceWithinCancelClock(path))
}

private func diskImagePathExists(_ presence: DiskImageDirectoryPresence) -> Bool? {
    switch presence {
    case .directory, .notDirectory:
        return true
    case .missing:
        return false
    case .stopped:
        return nil
    }
}

struct DiskImageNodeSnapshot {
    var mode: mode_t
    var nlink: UInt64
}

enum DiskImageNodeObservation {
    case value(DiskImageNodeSnapshot)
    case missing
    case stopped
}

/// `lstat` including link count. `.stopped` is not a missing path.
func diskImageLstatNode(_ path: String) -> DiskImageNodeObservation {
    let target = path
    let observed = diskImageValueWithinCopyClock { () -> DiskImageNodeObservation in
        var status = stat()
        guard target.withCString({ lstat($0, &status) }) == 0 else { return .missing }
        return .value(
            DiskImageNodeSnapshot(
                mode: status.st_mode,
                nlink: UInt64(status.st_nlink)
            )
        )
    }
    return observed ?? .stopped
}

/// Read an already-open descriptor until EOF. `nil` is the copy clock or a
/// finished error. It is not an empty file. `EINTR` is retried only after
/// `errno` is `EINTR` and the copy clock still allows another call.
func diskImageReadFDToEndWithinCopyClock(_ fd: Int32) -> Data? {
    var data = Data()
    while true {
        guard let chunk = diskImageReadWithinCopyClock(fd, maxCount: 65_536) else {
            return nil
        }
        if chunk.count > 0 {
            data.append(contentsOf: chunk.bytes)
            continue
        }
        if chunk.count == 0 { return data }
        if chunk.errnoValue == EINTR {
            let allowance = diskImageTreeSyscallAllowance(
                deadline: CooperativeLaunchStop.cancelClock?.deadline
            )
            if allowance == nil || (allowance ?? 0) > 0 { continue }
        }
        return nil
    }
}

/// `open` plus read of one path.
/// A stop during `read` is `nil`, not the bytes gathered so far.
func diskImageReadWholeFileWithinCopyClock(_ path: String) -> Data? {
    guard let file = diskImageOpenPathWithinCopyClock(path, O_RDONLY | O_CLOEXEC).descriptor() else { return nil }
    return diskImageReadFDToEndWithinCopyClock(file.raw)
}

/// `unlink` off the caller. `nil` is not a missing file. A finished `false`
/// is the syscall's own failure, including `ENOENT` after the call returned.
func diskImageUnlinkWithinCopyClock(_ path: String) -> Bool? {
    diskImageUnlink(path, perform: diskImagePerformWithinCopyClock)
}

/// Image unlink after the volume is gone. A spent copy budget must not
/// skip it while the cancel clock still has the detach reserve.
func diskImageUnlinkWithinCancelClock(_ path: String) -> Bool? {
    diskImageUnlink(path, perform: diskImagePerformWithinCancelClock)
}

private func diskImageUnlink(
    _ path: String,
    perform: (@escaping @Sendable () -> Bool) -> Bool?
) -> Bool? {
    let target = path
    return perform {
        target.withCString { unlink($0) == 0 }
    }
}

/// `lstat` then `unlink` of one regular file this process recorded.
/// `.stopped` is not gone: the caller must fail the restore instead of
/// marking the original restored. A finished miss, or a different inode,
/// is success and does not unlink. A finished unlink failure is failure.
func diskImageRemoveOwnedRegular(path: String, device: UInt64, inode: UInt64) -> Bool {
    switch diskImageObservePath(path) {
    case .stopped:
        return false
    case .missing:
        return true
    case .value(let snapshot):
        guard snapshot.device == device,
            snapshot.inode == inode,
            (snapshot.mode & S_IFMT) == S_IFREG
        else {
            return true
        }
        return diskImageUnlinkWithinCopyClock(path) == true
    }
}

/// `rename` off the caller. `nil` does not set `EXDEV`: a stopped rename is
/// not a cross-device failure, and the caller must not start the other
/// install path while this one is still inside the syscall. A finished
/// failure copies the worker's `errno` back.
func diskImageRenameWithinCopyClock(_ from: String, _ to: String) -> Bool? {
    let source = from
    let destination = to
    // 0 when the rename succeeded; otherwise the worker's errno (EIO if unset).
    let failure = diskImageValueWithinCopyClock { () -> Int32 in
        let renamed = source.withCString { src in
            destination.withCString { dst in
                rename(src, dst) == 0
            }
        }
        if renamed { return 0 }
        return errno == 0 ? EIO : errno
    }
    guard let failure else {
        errno = EIO
        return nil
    }
    if failure != 0 {
        errno = failure
        return false
    }
    return true
}

/// `stat` size off the caller. `nil` is a clock stop or a finished miss,
/// not a zero-length file.
func diskImageFileSizeWithinCopyClock(_ path: String) -> off_t? {
    let target = path
    let size = diskImageValueWithinCopyClock { () -> off_t? in
        var status = stat()
        guard target.withCString({ stat($0, &status) }) == 0 else { return nil }
        return status.st_size
    }
    return size ?? nil
}

/// An `EINTR` from `read` or `write` may be retried only while the copy
/// clock still allows another call. A due clock does not spin.
func diskImageInterruptedReadMayRetry(errnoValue: Int32, clockAllowsAnotherCall: Bool) -> Bool {
    errnoValue == EINTR && clockAllowsAnotherCall
}

struct DiskImageIOResult: Sendable {
    var count: Int
    var errnoValue: Int32
    var bytes: [UInt8]
}

/// One `read`, on a duplicate fd, off the caller. `nil` is the copy clock.
/// `EINTR` is returned to the caller so the retry can see the clock.
func diskImageReadWithinCopyClock(_ fd: Int32, maxCount: Int) -> DiskImageIOResult? {
    // The buffer belongs to the worker, so a stopped read never writes
    // into memory the caller still holds.
    let size = max(maxCount, 1)
    return diskImageValueWithinCopyClock(duplicating: fd) { copy -> DiskImageIOResult in
        var bytes = [UInt8](repeating: 0, count: size)
        let count = bytes.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return read(copy, base, raw.count)
        }
        let errnoValue = count < 0 ? errno : 0
        let kept = count > 0 ? Array(bytes.prefix(count)) : []
        return DiskImageIOResult(count: count, errnoValue: errnoValue, bytes: kept)
    }
}

/// One `write`, on a duplicate fd, off the caller. The bytes live in the
/// worker until `write` returns, including when the caller has already left.
func diskImageWriteWithinCopyClock(
    _ fd: Int32,
    bytes: [UInt8],
    offset: Int,
    count: Int
) -> DiskImageIOResult? {
    let payload = bytes
    return diskImageValueWithinCopyClock(duplicating: fd) { copy -> DiskImageIOResult in
        let wrote = payload.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            let start = base.advanced(by: offset)
            return write(copy, start, count)
        }
        let errnoValue = wrote < 0 ? errno : 0
        return DiskImageIOResult(count: wrote, errnoValue: errnoValue, bytes: [])
    }
}

/// One publication stat on the cancel clock. `nil` means the clock was
/// already due, or the stat was still blocked when the allowance ended, so
/// the caller must not clear. A nil local deadline still sees the shared
/// clock. Both nil still starts the stat, and a cancel that arms during
/// that stat stops it. The stat does not run on the caller.
func diskImageStatObservingCancelClock(
    localDeadline: Date?,
    sharedDeadline: Date?,
    now: Date = Date(),
    liveDeadline: @escaping @Sendable () -> Date? = { diskImageLiveCancelDeadline() },
    stat: @escaping @Sendable () -> Bool
) -> Bool? {
    let end = diskImageRecheckStatDeadline(local: localDeadline, shared: sharedDeadline)
    switch diskImageRecheckStatBudget(cancelDeadline: end, now: now) {
    case .skip:
        return nil
    case .uncancelled:
        return diskImageWaitForStat(allowance: nil, liveDeadline: liveDeadline, stat: stat)
    case .limited(let allowance):
        return diskImageWaitForStat(allowance: allowance, liveDeadline: liveDeadline, stat: stat)
    }
}
