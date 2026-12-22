#if os(macOS)
import Darwin
import Foundation
import RVDomain
import Synchronization

func collectTree(root: Int32, checkDevice: UInt64) -> [String: TreeEntry]? {
    var entries: [String: TreeEntry] = [:]
    var special: [String]?
    guard readTree(fd: root, prefix: "", expectedDevice: checkDevice, into: &entries, special: &special) else {
        return nil
    }
    return entries
}

/// The volume walk for publish. A FIFO, socket, or device node is listed in
/// `special` (relative names) instead of failing the walk, so publish can
/// refuse that one entry by name.
func collectPublishTree(root: Int32, checkDevice: UInt64) -> (entries: [String: TreeEntry], special: [String])? {
    var entries: [String: TreeEntry] = [:]
    var special: [String]? = []
    guard readTree(fd: root, prefix: "", expectedDevice: checkDevice, into: &entries, special: &special) else {
        return nil
    }
    return (entries, special ?? [])
}

/// One duplicating tree syscall on the copy clock with the tree's live
/// stop. `nil` is the clock; a failed duplicate returns `duplicateFailed`.
private func treeSyscallValue<Value: Sendable>(
    _ fd: Int32,
    allowance: TimeInterval?,
    duplicateFailed: Value? = nil,
    abandoned: @escaping @Sendable (Value) -> Void = { _ in },
    _ body: @escaping @Sendable (Int32) -> Value
) -> Value? {
    diskImageValue(
        duplicateFailed: duplicateFailed,
        abandoned: abandoned,
        performDuplicating: {
            diskImageWaitForStat(
                duplicating: fd,
                allowance: allowance,
                liveDeadline: { treeSyscallLiveStop() },
                $0
            )
        },
        body
    )
}

private func treeSyscallLiveStop() -> Date? {
    let now = Date()
    if blockingWorkIsCancelled() {
        CooperativeLaunchStop.noteCancel(now: now)
    }
    return diskImageTreeCopyStop(
        deadline: CooperativeLaunchStop.cancelClock?.deadline,
        now: now
    )
}

enum ClockedStat {
    case value(stat)
    case failed
    case stopped
}

func fstatatObservingCopyClock(_ dirfd: Int32, _ name: String) -> ClockedStat {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return .stopped }
    let observed = treeSyscallValue(dirfd, allowance: allowance, duplicateFailed: .failed) {
        copy -> ClockedStat in
        var status = stat()
        let stated = name.withCString {
            fstatat(copy, $0, &status, AT_SYMLINK_NOFOLLOW) == 0
        }
        close(copy)
        return stated ? .value(status) : .failed
    }
    return observed ?? .stopped
}

func fstatatWithinCopyClock(_ dirfd: Int32, _ name: String) -> stat? {
    if case let .value(status) = fstatatObservingCopyClock(dirfd, name) { return status }
    return nil
}

/// Tri-state like every clocked mutator: nil means the clock stopped
/// with the call possibly still in flight on a parked worker. Callers
/// that mutate the saved tree must fence the workspace rename on nil.
func fchmodWithinCopyClock(_ fd: Int32, _ mode: mode_t) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    return diskImageWaitForStat(
        duplicating: fd,
        allowance: allowance,
        liveDeadline: { treeSyscallLiveStop() }
    ) { copy in
        let changed = fchmod(copy, mode) == 0
        close(copy)
        return changed
    }
}

func fstatWithinCopyClock(_ fd: Int32) -> stat? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    let stated = treeSyscallValue(fd, allowance: allowance) { copy -> stat? in
        var status = stat()
        let ok = fstat(copy, &status) == 0
        close(copy)
        return ok ? status : nil
    }
    return stated ?? nil
}

private func ownersIgnoredWithinCopyClock(_ dirfd: Int32) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    // A failed duplicate or fstatfs is `false`; only the clock is nil.
    return treeSyscallValue(dirfd, allowance: allowance, duplicateFailed: false) { copy -> Bool in
        var status = statfs()
        let stated = fstatfs(copy, &status) == 0
        close(copy)
        return stated && status.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
    }
}

/// Whether the folder at `dirfd` holds a `.git` file naming a linked
/// worktree. A `.git` that is a folder, a link or too large is no marker.
/// `nil` is the copy clock, or a `.git` that is there but can't be read:
/// the walk then stops rather than read the folder one way here and
/// another way in the next walk (publish would take the difference for
/// the agent's removals).
func holdsLinkedWorktreeMarkerWithinCopyClock(_ dirfd: Int32) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    let answer = treeSyscallValue(dirfd, allowance: allowance) { copy -> Bool? in
        defer { close(copy) }
        let marker = BoxGuestPlan.gitMarkerName.withCString {
            openat(copy, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard marker >= 0 else { return errno == ELOOP || errno == ENOENT ? false : nil }
        defer { close(marker) }
        let limit = BoxGuestPlan.maximumGitMarkerBytes
        var status = stat()
        guard fstat(marker, &status) == 0 else { return nil }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= limit else { return false }
        var buffer = [UInt8](repeating: 0, count: limit + 1)
        let count = read(marker, &buffer, buffer.count)
        guard count >= 0 else { return nil }
        guard count <= limit else { return false }
        return BoxGuestPlan.isLinkedWorktreeMarker(buffer.prefix(count))
    }
    return answer ?? nil
}

func readlinkWithinCopyClock(_ dirfd: Int32, _ name: String) -> String? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    let text = treeSyscallValue(dirfd, allowance: allowance) { copy -> String? in
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = name.withCString { readlinkat(copy, $0, &buffer, buffer.count - 1) }
        close(copy)
        guard count >= 0, count < buffer.count - 1 else { return nil }
        return String(
            decoding: buffer.prefix(count).map { UInt8(bitPattern: $0) },
            as: UTF8.self
        )
    }
    return text ?? nil
}

func symlinkWithinCopyClock(_ dirfd: Int32, _ name: String, _ target: String) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    return diskImageWaitForStat(
        duplicating: dirfd,
        allowance: allowance,
        liveDeadline: { treeSyscallLiveStop() }
    ) { copy in
        let linked = name.withCString { item in
            target.withCString { link in
                symlinkat(link, copy, item) == 0
            }
        }
        close(copy)
        return linked
    }
}

func mkdiratWithinCopyClock(_ dirfd: Int32, _ name: String, _ mode: mode_t) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    return diskImageWaitForStat(
        duplicating: dirfd,
        allowance: allowance,
        liveDeadline: { treeSyscallLiveStop() }
    ) { copy in
        let created = name.withCString { mkdirat(copy, $0, mode) == 0 }
        close(copy)
        return created
    }
}

/// `-1` with `stopped == true` means the copy clock returned while the
/// open may still be inside `openat`: with `O_CREAT` the file can still
/// appear after the caller moves on. `-1` with `stopped == false` is a
/// finished failure. A zero allowance never starts the open, so it is
/// a finished failure for fencing purposes: nothing is parked.
func openatOutcomeWithinCopyClock(
    _ dirfd: Int32,
    _ name: String,
    _ flags: Int32,
    _ mode: mode_t = 0
) -> (fd: Int32, stopped: Bool) {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return (-1, false) }
    // A descriptor the worker opens after the clock stopped is closed by
    // the worker (the old holder closed it in deinit). A failed duplicate
    // is a finished failure.
    let opened = treeSyscallValue(
        dirfd,
        allowance: allowance,
        duplicateFailed: -1,
        abandoned: { fd in if fd >= 0 { close(fd) } }
    ) { copy -> Int32 in
        let fd = name.withCString { openat(copy, $0, flags, mode) }
        close(copy)
        return fd
    }
    guard let opened else { return (-1, true) }
    return (opened >= 0 ? opened : -1, false)
}

func openatWithinCopyClock(
    _ dirfd: Int32,
    _ name: String,
    _ flags: Int32,
    _ mode: mode_t = 0
) -> Int32 {
    openatOutcomeWithinCopyClock(dirfd, name, flags, mode).fd
}

private func readTree(
    fd: Int32,
    prefix: String,
    expectedDevice: UInt64,
    into entries: inout [String: TreeEntry],
    special: inout [String]?
) -> Bool {
    if directoryReadMayContinue(cancelClockAllowsTreeCopy()) == false { return false }
    guard let names = directoryNames(fd, isWorkspaceRoot: prefix.isEmpty) else { return false }
    for name in names {
        if directoryReadMayContinue(cancelClockAllowsTreeCopy()) == false { return false }
        let relative = prefix.isEmpty ? name : prefix + "/" + name
        guard let status = fstatatWithinCopyClock(fd, name),
            device(of: status) == expectedDevice
        else {
            return false
        }
        guard let stamp = stamp(of: status) else {
            // Not a file, directory, or symlink. Only the publish walk
            // collects it; every other walk fails closed as before.
            guard special != nil else { return false }
            special?.append(relative)
            continue
        }
        let bytes = stamp.kind == .regular ? UInt64(status.st_size) : 0
        entries[relative] = TreeEntry(stamp: stamp, mode: modeBits(status.st_mode), bytes: bytes)
        if stamp.kind == .directory {
            let child = openatWithinCopyClock(
                fd,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard child >= 0 else { return false }
            let ok = readTree(
                fd: child,
                prefix: relative,
                expectedDevice: expectedDevice,
                into: &entries,
                special: &special
            )
            close(child)
            if ok == false { return false }
        }
    }
    return true
}

/// Copy names onto the volume as new inodes. A regular file whose link count
/// rose after the snapshot aborts the launch before the agent runs.
func copyTree(
    from source: Int32,
    to destination: Int32,
    expectDevice: UInt64,
    isWorkspaceRoot: Bool = true
) -> Bool {
    if cancelClockAllowsTreeCopy() == false { return false }
    guard let names = directoryNames(source, isWorkspaceRoot: isWorkspaceRoot) else {
        return false
    }
    for name in names {
        if cancelClockAllowsTreeCopy() == false { return false }
        guard let status = fstatatWithinCopyClock(source, name),
            device(of: status) == expectDevice,
            let kind = stamp(of: status)?.kind
        else {
            return false
        }
        let mode = modeBits(status.st_mode)
        switch kind {
        case .directory:
            // Owner-only until the children land: a 0555 directory would refuse
            // their creates. The fchmod below sets the real mode (and sidesteps umask).
            guard mkdiratWithinCopyClock(destination, name, 0o700) == true else {
                return false
            }
            let childSource = openatWithinCopyClock(
                source,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            let childDest = openatWithinCopyClock(
                destination,
                name,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard childSource >= 0, childDest >= 0 else {
                if childSource >= 0 { close(childSource) }
                if childDest >= 0 { close(childDest) }
                return false
            }
            let copied = copyTree(
                from: childSource,
                to: childDest,
                expectDevice: expectDevice,
                isWorkspaceRoot: false
            )
            let modeOK = copied && fchmodWithinCopyClock(childDest, mode) == true
            close(childSource)
            close(childDest)
            if modeOK == false { return false }
        case .symlink:
            guard let target = readlinkWithinCopyClock(source, name) else {
                return false
            }
            if symlinkWithinCopyClock(destination, name, target) != true {
                return false
            }
        case .regular:
            if status.st_nlink > 1 {
                return false
            }
            let input = openatWithinCopyClock(
                source,
                name,
                O_RDONLY | O_NOFOLLOW | O_CLOEXEC
            )
            guard input >= 0 else {
                return false
            }
            guard let again = fstatWithinCopyClock(input), again.st_nlink <= 1 else {
                close(input)
                return false
            }
            // Owner-only while bytes and xattrs land: `fsetxattr` checks the
            // inode mode, not the descriptor, so a 0444 create cannot take
            // `com.apple.provenance`. The fchmod below sets the real mode.
            let output = openatWithinCopyClock(
                destination,
                name,
                O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC | O_WRONLY,
                0o600
            )
            guard output >= 0 else {
                close(input)
                return false
            }
            let copied = copyFileDataObservingCancelClock(from: input, to: output)
            let modeOK = copied && fchmodWithinCopyClock(output, mode) == true
            close(input)
            close(output)
            if modeOK == false { return false }
        }
    }
    return true
}

/// The one clock `Flag.cancel()` armed. A copy stops while `detachCap` is
/// still left, so unmount and detach run inside the 8-second return.
/// No clock means the copy is not clipped. This does not arm a second clock.
func cancelClockAllowsTreeCopy(now: Date = Date()) -> Bool {
    if blockingWorkIsCancelled() {
        CooperativeLaunchStop.noteCancel(now: now)
    }
    guard blockingWorkIsCancelled() || CooperativeLaunchStop.cancelClock?.deadline != nil else {
        return true
    }
    return DiskImageCancelBudget.copyMayContinue(
        deadline: CooperativeLaunchStop.cancelClock?.deadline,
        now: now
    )
}

/// File bytes in chunks so a tree larger than the time left stops before
/// detach is skipped. The xattr copy uses that same clock and does not run
/// once only the detach reserve is left.
func copyFileDataObservingCancelClock(from source: Int32, to destination: Int32) -> Bool {
    copyFileDataOutcomeObservingCancelClock(from: source, to: destination) == .finished
}

func copyFileDataOutcomeObservingCancelClock(
    from source: Int32,
    to destination: Int32
) -> DiskImageCopyOutcome {
    copyFileLeavingDetachReserveOutcome(
        from: source,
        to: destination,
        mayContinue: publishCopyMayContinue,
        copyXattr: copyExtendedAttributes
    )
}

func publishCopyMayContinue(_ point: CopyClockPoint) -> Bool {
    _ = point
    return cancelClockAllowsTreeCopy()
}

func copyExtendedAttributes(_ source: Int32, _ destination: Int32) -> Bool {
    copyXattrsObservingClock(from: source, to: destination) {
        cancelClockAllowsTreeCopy()
    }
}



/// A rename relative to `dirfd`, off the caller. `body` gets a duplicate of
/// `dirfd` and returns the syscall's result. Nil is a clock stop with the
/// rename possibly still in flight.
func renameatWithinCopyClock(
    _ dirfd: Int32,
    _ body: @escaping @Sendable (Int32) -> Int32
) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    return diskImageWaitForStat(
        duplicating: dirfd,
        allowance: allowance,
        liveDeadline: { treeSyscallLiveStop() }
    ) { copy in
        let renamed = body(copy) == 0
        close(copy)
        return renamed
    }
}

/// Same device, inode, and kind. Link count is not compared.
func sameInode(_ stamp: WorkspaceInodeStamp, _ status: stat) -> Bool {
    stamp.device == device(of: status)
        && stamp.inode == UInt64(status.st_ino)
        && kind(of: status.st_mode) == stamp.kind
}

func unlinkatWithinCopyClock(_ dirfd: Int32, _ name: String, _ flags: Int32) -> Bool? {
    let allowance = diskImageTreeSyscallAllowance(
        deadline: CooperativeLaunchStop.cancelClock?.deadline
    )
    if let allowance, allowance <= 0 { return nil }
    return diskImageWaitForStat(
        duplicating: dirfd,
        allowance: allowance,
        liveDeadline: { treeSyscallLiveStop() }
    ) { copy in
        let removed = name.withCString { unlinkat(copy, $0, flags) == 0 }
        close(copy)
        return removed
    }
}

func directoryNames(_ dirfd: Int32, isWorkspaceRoot: Bool) -> [String]? {
    directoryNamesAndSkipped(dirfd, isWorkspaceRoot: isWorkspaceRoot)?.names
}

/// `directoryNames`, and the build folders it left out (names).
func directoryNamesAndSkipped(_ dirfd: Int32, isWorkspaceRoot: Bool) -> (names: [String], skipped: [String])? {
    guard let listed = readDirectoryNames(dirfd, mayContinue: { cancelClockAllowsTreeCopy() }) else {
        return nil
    }
    let siblings = Set(listed)
    // Another checkout inside the project (a linked worktree): every walk
    // reads it as empty (BoxGuestPlan.isLinkedWorktreeMarker), so the copy
    // holds the folder alone and publish never writes or removes its names.
    if isWorkspaceRoot == false, siblings.contains(BoxGuestPlan.gitMarkerName) {
        guard let linked = holdsLinkedWorktreeMarkerWithinCopyClock(dirfd) else { return nil }
        if linked { return ([], []) }
    }
    var names: [String] = []
    var skipped: [String] = []
    for name in listed {
        // Build folders and caches (`BoxGuestPlan.copySkippedFolders`) stay
        // out of the box copy at any depth: folders only (a file or link of
        // that name is content), and `target` only beside Cargo.toml,
        // pom.xml or build.sbt. Every walk reads names here (the snapshot,
        // the copy, the publish walk, the saved-tree checks, abandonment),
        // so publish never sees, writes or removes them.
        if BoxGuestPlan.skipsInCopy(name, isDirectory: { true }, hasSibling: siblings.contains) {
            switch fstatatObservingCopyClock(dirfd, name) {
            case .stopped:
                return nil
            case let .value(status) where kind(of: status.st_mode) == .directory:
                skipped.append(name)
                continue
            default:
                break
            }
        }
        // Volume bookkeeping is never workspace content. On filesystems
        // that ignore ownership (workspace volumes) the owner gate cannot
        // distinguish the daemon's copy, so root-level daemon names skip
        // regardless of apparent owner; where ownership is honored only a
        // root-owned copy skips. A nested same-named directory remains part
        // of the boundary.
        if isWorkspaceRoot, WorkspaceFilesystemMetadata.isBookkeepingName(name) {
            switch fstatatObservingCopyClock(dirfd, name) {
            case .stopped:
                return nil
            case .failed:
                break
            case let .value(status):
                guard let ownersIgnored = ownersIgnoredWithinCopyClock(dirfd) else {
                    return nil
                }
                if WorkspaceFilesystemMetadata.shouldSkip(
                    name: name,
                    isRootChild: true,
                    isDirectory: kind(of: status.st_mode) == .directory,
                    isSymbolicLink: kind(of: status.st_mode) == .symlink,
                    ownerUid: status.st_uid,
                    ownersIgnored: ownersIgnored
                ) {
                    continue
                }
            }
        }
        names.append(name)
    }
    return (names, skipped)
}

func acceptableSavedInode(_ captured: WorkspaceInodeStamp, _ status: stat) -> Bool {
    guard let live = stamp(of: status) else { return false }
    return workspaceInodeAcceptableForPublish(captured: captured, live: live)
}

func stamp(of status: stat) -> WorkspaceInodeStamp? {
    guard let kind = kind(of: status.st_mode) else { return nil }
    return WorkspaceInodeStamp(
        device: device(of: status),
        inode: UInt64(status.st_ino),
        linkCount: UInt64(status.st_nlink),
        kind: kind
    )
}

func kind(of mode: mode_t) -> WorkspaceInodeStamp.Kind? {
    switch mode & S_IFMT {
    case S_IFREG: return .regular
    case S_IFDIR: return .directory
    case S_IFLNK: return .symlink
    default: return nil
    }
}

func modeBits(_ mode: mode_t) -> mode_t {
    mode & 0o777
}

func device(of status: stat) -> UInt64 {
    UInt64(status.st_dev)
}
#endif
