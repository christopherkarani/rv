#if os(macOS)
import Darwin
import Foundation
import RVDomain
import Synchronization

/// Tears a workspace disk down without asking DiskArbitration to unmount.
/// Arbitration-mediated unmounts wedge when diskarbitrationd is
/// unresponsive (after which `hdiutil detach` fails "Resource busy"),
/// while a direct `umount` completes in milliseconds and detaching the
/// bare disk afterwards succeeds.
@discardableResult
func detachWorkspaceDisk(_ disk: String, mountPoint: String?) -> Bool {
    let clock = CooperativeLaunchStop.adoptCancelClock(DiskImageCancelClock())
    clock.armIfWorkCancelled()
    if let mountPoint {
        let plain = clock.deadline == nil
            ? nil
            : min(DiskImageCancelBudget.cancelledDetachHelpers().plainUnmount, clock.remaining)
        unmountDirect(
            mountPoint,
            onlySource: disk,
            plainDeadline: plain,
            forceDeadline: clock.deadline == nil ? nil : cancelledForceUnmountBudget(clock),
            clock: clock
        )
    }
    if clock.deadline != nil || blockingWorkIsCancelled() {
        clock.armWithSpentSinceCancel()
        let detachLeft = min(DiskImageCancelBudget.detachCap, clock.remaining)
        if detachLeft <= 0 { return false }
        let cancelledDetach = runTool(
            ["/usr/bin/hdiutil", "detach", "-force", "-quiet", disk],
            honorCancellation: false,
            deadline: detachLeft,
            clock: clock
        )
        return DiskImageCancelBudget.preemptCleanupSucceeded(
            status: cancelledDetach.status,
            timedOut: cancelledDetach.timedOut
        )
    }
    let detached = runTool(
        ["/usr/bin/hdiutil", "detach", "-force", "-quiet", disk],
        honorCancellation: false,
        clock: clock
    )
    return DiskImageCancelBudget.preemptCleanupSucceeded(
        status: detached.status,
        timedOut: detached.timedOut
    )
}

func unlinkImageIfDetached(_ image: String?, detachSucceeded: Bool) {
    guard let image, diskImageMayRemoveImage(detachSucceeded: detachSucceeded) else { return }
    _ = diskImageUnlinkWithinCopyClock(image)
}

/// File-level so `detachWorkspaceDisk` uses the same 0.5s force slice
/// `cancelledSequenceBudget` counts. `remaining - 1` let one holder
/// occupy the lock until the other teardown's clock expired.
private func cancelledForceUnmountBudget(_ clock: DiskImageCancelClock) -> TimeInterval {
    DiskImageCancelBudget.cancelledForceSlice(remaining: clock.remaining)
}

/// Direct `umount` of our own volume. Only runs when the mountpoint's
/// statfs source is our disk, so a reused path never unmounts a foreign
/// volume. Plain unmount first; forced only while our source is still
/// mounted (open descriptors make the plain call fail busy).
func unmountDirect(
    _ mountPoint: String,
    onlySource disk: String,
    plainDeadline: TimeInterval? = nil,
    forceDeadline: TimeInterval? = nil,
    clock: DiskImageCancelClock = DiskImageCancelClock()
) {
    func isOurs(_ source: String?) -> Bool {
        guard let source else { return false }
        return source == disk || source.hasPrefix(disk + "s")
    }
    guard isOurs(workspaceMountSource(mountPoint)) else { return }
    _ = runTool(
        ["/sbin/umount", mountPoint],
        honorCancellation: false,
        deadline: plainDeadline,
        clock: clock
    )
    guard isOurs(workspaceMountSource(mountPoint)) else { return }
    let force = clock.deadline == nil ? forceDeadline : cancelledForceUnmountBudget(clock)
    if clock.deadline != nil, (force ?? 0) <= 0 { return }
    _ = runTool(
        ["/sbin/umount", "-f", mountPoint],
        honorCancellation: false,
        deadline: force,
        clock: clock
    )
}

/// Runs inside `DiskImageToolSerialization.lock`, once the stopped helper has
/// exited: one that is alive can still publish. Unlink is immediate. A
/// follow-up detach or unmount uses `runToolBody` directly so it does not
/// take the lock again, and stays on this helper's own image or mount. The
/// reap after SIGKILL is bounded by `returnDeadline`.
func applyPreemptCleanup(
    _ plan: PreemptedDiskHelperCleanup,
    returnDeadline: Date,
    clock: DiskImageCancelClock
) -> PreemptCleanupOutcome {
    guard diskImageCleanupConfinedToCaller(plan) else { return .mayStillAppear(busy: false) }
    let follow: [String]
    switch plan {
    case .none:
        return .finished
    case .unlinkSparseImage(let path):
        // Create does not publish a disk.
        return diskImageUnlinkWithinCopyClock(path) == nil ? .mayStillAppear(busy: false) : .finished
    case .detachImage(let image):
        // Detach takes the published devname, never the image path.
        switch workspaceImageDevice(image, returnDeadline: returnDeadline, clock: clock) {
        case .device(let device): follow = DiskImageCancelBudget.detachArguments(device: device)
        case .absent: return .finished
        case .unknown: return .mayStillAppear(busy: false)
        }
    case .unmount:
        guard let unmount = plan.followUpArguments else { return .mayStillAppear(busy: false) }
        follow = unmount
    }
    let ran = runToolBody(
        follow,
        honorCancellation: false,
        deadline: min(DiskImageCancelBudget.preemptCleanup, max(0, returnDeadline.timeIntervalSinceNow)),
        yieldToPriorityWaiter: false,
        returnDeadline: returnDeadline,
        clock: clock
    )
    if ran.helperStillAlive { return .mayStillAppear(busy: false) }
    return .afterDetach(
        status: ran.output.status,
        timedOut: ran.output.timedOut,
        output: ran.output.stderr + "\n" + ran.output.stdout
    )
}

/// `hdiutil info`, parsed. Nil when it did not answer or did not parse. Runs
/// inside the serialization lock, so it uses `runToolBody`.
private func attachedWorkspaceImages(
    returnDeadline: Date,
    clock: DiskImageCancelClock
) -> (images: [AttachedWorkspaceImage], rows: Int)? {
    let infoBudget = diskImageListedInfoBudget(
        sliceDeadline: returnDeadline,
        localDeadline: clock.deadline,
        sharedDeadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    guard infoBudget > 0 else { return nil }
    let info = runToolBody(
        ["/usr/bin/hdiutil", "info", "-plist"],
        honorCancellation: false,
        deadline: infoBudget,
        yieldToPriorityWaiter: false,
        returnDeadline: returnDeadline,
        clock: clock
    )
    if info.helperStillAlive || info.output.timedOut || info.output.status != 0 { return nil }
    guard let data = info.output.stdout.data(using: .utf8),
        let images = AttachedWorkspaceImage.parse(hdiutilInfo: data),
        let rows = AttachedWorkspaceImage.listedImageCount(hdiutilInfo: data)
    else { return nil }
    return (images, rows)
}

/// `hdiutil info` for one image or mount point.
func workspaceImageListing(
    _ identity: String,
    returnDeadline: Date,
    clock: DiskImageCancelClock
) -> DiskListing {
    guard let (images, rows) = attachedWorkspaceImages(returnDeadline: returnDeadline, clock: clock) else {
        return .noAnswer
    }
    return DiskListing(
        rows: rows,
        identity: identity,
        imagePaths: images.map(\.imagePath),
        mountPoints: images.compactMap(\.mountPoint)
    )
}

private enum WorkspaceImageDevice {
    case device(String)
    /// A parsed listing that does not contain the image.
    case absent
    case unknown
}

/// The whole-disk device `hdiutil info` currently publishes for `image`.
/// `hdiutil detach` needs that devname; the image path is not accepted.
private func workspaceImageDevice(
    _ image: String,
    returnDeadline: Date,
    clock: DiskImageCancelClock
) -> WorkspaceImageDevice {
    guard let (images, rows) = attachedWorkspaceImages(returnDeadline: returnDeadline, clock: clock) else {
        return .unknown
    }
    guard let match = images.first(where: { diskImageSamePath($0.imagePath, image) }) else {
        return rows > 0 ? .absent : .unknown
    }
    guard let raw = match.device, let device = DiskImageCancelBudget.wholeDiskDevice(raw) else {
        return .unknown
    }
    return .device(device)
}

enum RetainedImage {
    case retained(String)
    /// The cancel clock stopped the move. The image is where it was.
    case stopped
    /// No unused retained name could be taken. The image is where it was.
    case left
    /// The path is not the recorded image: a different inode, a symlink, a
    /// non-regular file, or a hard-linked one. Nothing was moved.
    case notOurs
}

/// Moves the detached image of a rejected workspace to a name nothing
/// sweeps: `rv-rejected-<token>-<UTC>.sparseimage` beside it. The
/// `rv-inode-` prefix is what `rv workspace leftovers` lists for deletion,
/// and recovery unlinks only the recorded path, so the new name is neither.
/// `RENAME_EXCL` never replaces a file. The image sits in a directory the
/// cage can write, so the path is untrusted: it is `lstat`ed and must be the
/// recorded regular file with one link before the move (`.notOurs`
/// otherwise), and the mode is narrowed to 0600 through a descriptor opened
/// `O_NOFOLLOW` that is checked against the same inode, never by path. A
/// failed narrowing does not undo the move, because the data is already safe.
func retainRejectedImage(
    _ source: String,
    device: UInt64?,
    inode: UInt64?,
    now: Date = Date()
) -> RetainedImage {
    guard let device, let inode else { return .notOurs }
    let url = URL(fileURLWithPath: source)
    var stem = url.deletingPathExtension().lastPathComponent
    if stem.hasPrefix("rv-inode-") {
        stem = "rv-rejected-" + stem.dropFirst("rv-inode-".count)
    } else {
        stem += "-rejected"
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "UTC")
    formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
    let stamp = formatter.string(from: now)
    let directory = url.deletingLastPathComponent()
    for attempt in 0..<10 {
        let suffix = attempt == 0 ? "" : "-\(attempt)"
        let destination = directory
            .appendingPathComponent("\(stem)-\(stamp)\(suffix).sparseimage").path
        let moved = diskImageValueWithinCancelClock {
            moveRecordedImage(from: source, to: destination, device: device, inode: inode)
        }
        guard let moved else { return .stopped }
        switch moved {
        case .moved: return .retained(destination)
        case .notOurs: return .notOurs
        case .nameTaken: continue
        }
    }
    return .left
}

private enum RetainMove {
    case moved
    case notOurs
    case nameTaken
}

/// Runs on the cancel-clock worker. `lstat` pins the recorded identity, the
/// exclusive rename moves that name, and `fchmod` runs on a descriptor that
/// `fstat` proves is the same inode, so a link planted after the check is
/// never chmodded.
private func moveRecordedImage(
    from source: String,
    to destination: String,
    device: UInt64,
    inode: UInt64
) -> RetainMove {
    var before = stat()
    guard source.withCString({ lstat($0, &before) }) == 0,
        (before.st_mode & S_IFMT) == S_IFREG,
        before.st_nlink == 1,
        UInt64(before.st_dev) == device,
        UInt64(before.st_ino) == inode
    else {
        return .notOurs
    }
    let renamed = source.withCString { from in
        destination.withCString { to in
            renamex_np(from, to, UInt32(RENAME_EXCL)) == 0
        }
    }
    guard renamed else { return .nameTaken }
    let fd = destination.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
    guard fd >= 0 else { return .moved }
    defer { close(fd) }
    var after = stat()
    if fstat(fd, &after) == 0,
        (after.st_mode & S_IFMT) == S_IFREG,
        UInt64(after.st_dev) == device,
        UInt64(after.st_ino) == inode
    {
        _ = fchmod(fd, 0o600)
    }
    return .moved
}

#endif
