#if os(macOS)
import Darwin
import Foundation
import RVDomain
import RVIsolationCore
import Synchronization

/// The project as it is before the launch. A file with a second name could
/// be written from outside the volume, so it refuses the launch.
private func captureOriginalTree(
    at workspacePath: String
) -> Result<(device: UInt64, entries: [String: TreeEntry]), IsolationApplyError> {
    let root: OwnedDescriptor
    switch diskImageOpenPathWithinCopyClock(workspacePath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) {
    case .opened(let folder): root = folder
    case .failed:
        WorkspaceBoundaryFaults.note(.readFolder)
        return .failure(.workspaceInodeBoundaryFailed)
    case .stopped:
        WorkspaceBoundaryFaults.note(.readFolder, timedOut: true)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    guard let status = fstatWithinCopyClock(root.raw) else {
        WorkspaceBoundaryFaults.note(.readFolder, timedOut: true)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    let device = device(of: status)
    guard let entries = collectTree(root: root.raw, checkDevice: device) else {
        WorkspaceBoundaryFaults.note(.readFolder)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    if entries.values.contains(where: { $0.kind == .regular && $0.stamp.linkCount > 1 }) {
        return .failure(.workspaceContainsInodeAlias)
    }
    return .success((device, entries))
}

func establishWorkspaceInodeBoundary(
    at workspacePath: String
) -> Result<WorkspaceInodeBoundary, IsolationApplyError> {
    if blockingWorkIsCancelled() {
        return .failure(.cancelled)
    }
    // A launch cancelled mid-establish can leave the project hidden at a
    // sibling `.rv-saved-*` with no journal record yet. Put it back (or
    // refuse, when the name is occupied) before opening anything.
    switch recoverOrphanedSavedTree(at: workspacePath) {
    case .blocked:
        WorkspaceBoundaryFaults.note(.savedTree)
        return .failure(.workspaceInodeBoundaryFailed)
    case .none, .restored:
        break
    }
    let originalDevice: UInt64
    let captured: [String: TreeEntry]
    switch captureOriginalTree(at: workspacePath) {
    case .failure(let error): return .failure(error)
    case .success(let original): (originalDevice, captured) = (original.device, original.entries)
    }

    let parent = PathText.deletingLastComponent(workspacePath)
    let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
    let savedPath = (parent as NSString).appendingPathComponent(".rv-saved-\(token)")
    let quarantinePath = (parent as NSString).appendingPathComponent(".rv-quarantine-\(token)")
    let byteCount = captured.values.reduce(UInt64(0)) { $0 + $1.bytes }
    // The trail a killed host leaves: no cleanup runs and no `.created`
    // record exists yet, so this marker is all that says where the project went.
    guard writeOrphanMarker(savedPath: savedPath, workspacePath: workspacePath) else {
        WorkspaceBoundaryFaults.note(.moveAside)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    guard renamePath(workspacePath, savedPath) else {
        retireOrphanMarker(savedPath: savedPath)
        WorkspaceBoundaryFaults.note(.moveAside)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    switch diskImageMkdirWithinCopyClock(workspacePath, 0o700) {
    case true:
        break
    case nil, false:
        // A parked mkdir landing after the rename-back fails EEXIST;
        // one that landed first is an empty directory the rename
        // replaces. Either way the tree must not stay hidden.
        restoreSavedOrMarkOrphan(savedPath: savedPath, workspacePath: workspacePath)
        WorkspaceBoundaryFaults.note(.mountPoint)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    let mounted: MountedDisk
    switch createMountedDisk(byteCount: byteCount, mountPoint: workspacePath, token: String(token)) {
    case .failure(let error):
        restoreSavedOrMarkOrphan(savedPath: savedPath, workspacePath: workspacePath)
        return .failure(error)
    case .success(let disk):
        mounted = disk
    }
    // Takes the directories over: a descriptor on the volume would hold the
    // mount, so they close before the detach.
    func failMounted(
        _ step: WorkspaceBoundaryFault.Step = .checkDisk,
        saved: consuming OwnedDescriptor? = nil,
        volume: consuming OwnedDescriptor? = nil
    ) -> Result<WorkspaceInodeBoundary, IsolationApplyError> {
        WorkspaceBoundaryFaults.note(step)
        _ = consume saved
        _ = consume volume
        let detached = detachWorkspaceDisk(mounted.disk, mountPoint: workspacePath)
        // No rmdir first: after detach the mount point is the empty
        // directory mkdir made, which rename replaces. A parked rmdir
        // could otherwise land on the restored tree.
        restoreSavedOrMarkOrphan(savedPath: savedPath, workspacePath: workspacePath)
        unlinkImageIfDetached(mounted.imagePath, detachSucceeded: detached)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    if diskImageChmodWithinCopyClock(workspacePath, 0o700) != true {
        return failMounted()
    }
    guard case let .device(volumeDevice) = observedDevice(workspacePath),
        volumeDevice != originalDevice
    else {
        return failMounted()
    }
    // `nil` means a read-only open may still be in flight. Renaming the
    // saved tree back is safe against it (the descriptor, if one lands,
    // is read-only and closed at once), and leaving the tree hidden is not.
    guard let saved = diskImageOpenPathWithinCopyClock(
        savedPath,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    ).descriptor() else {
        return failMounted()
    }
    guard let volume = diskImageOpenPathWithinCopyClock(
        workspacePath,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    ).descriptor() else {
        return failMounted(saved: saved)
    }
    guard let savedStatus = fstatWithinCopyClock(saved.raw),
        device(of: savedStatus) == originalDevice
    else {
        return failMounted(saved: saved, volume: volume)
    }
    guard copyTree(from: saved.raw, to: volume.raw, expectDevice: originalDevice) else {
        return failMounted(.copyIn, saved: saved, volume: volume)
    }
    guard let volumeStatus = fstatWithinCopyClock(volume.raw),
        device(of: volumeStatus) == volumeDevice,
        let mountSource = workspaceMountSource(workspacePath), mountSource.isEmpty == false
    else {
        return failMounted(saved: saved, volume: volume)
    }
    let imageIdentity = mounted.imagePath.flatMap(workspacePathIdentity)
    if mounted.imagePath != nil, imageIdentity?.isDirectory != false {
        return failMounted(saved: saved, volume: volume)
    }
    let boundary = WorkspaceInodeBoundary(
        workspacePath: workspacePath,
        savedPath: savedPath,
        quarantinePath: quarantinePath,
        imagePath: mounted.imagePath,
        disk: mounted.disk,
        volumeDevice: volumeDevice,
        savedDevice: originalDevice,
        savedInode: UInt64(savedStatus.st_ino),
        mountSource: mountSource,
        imageDevice: imageIdentity?.device,
        imageInode: imageIdentity?.inode,
        volume: volume,
        saved: saved,
        snapshot: captured.mapValues(\.stamp)
    )
    guard boundary.relocateHeldDescriptors(atLeast: 16) else {
        _ = boundary.discardAndRestore()
        return .failure(.workspaceInodeBoundaryFailed)
    }
    return .success(boundary)
}

private struct MountedDisk {
    var disk: String
    var imagePath: String?
}

struct TreeEntry {
    var stamp: WorkspaceInodeStamp
    var mode: mode_t
    var bytes: UInt64
    var kind: WorkspaceInodeStamp.Kind { stamp.kind }
}

private func createMountedDisk(
    byteCount: UInt64,
    mountPoint: String,
    token: String
) -> Result<MountedDisk, IsolationApplyError> {
    // 7.2: rv's own folder, never the per-user temp folder the cage can
    // write (R3). No fallback: a folder that can't be made safe fails the
    // launch.
    guard let folder = WorkspaceHostLocation.configurationDirectory()
        .flatMap(CageImagePlan.prepareFolder(configurationDirectory:))
    else {
        WorkspaceBoundaryFaults.note(.imageFolder)
        return .failure(.workspaceInodeBoundaryFailed)
    }
    let image = CageImagePlan.imagePath(folder: folder, token: token)
    let free = (try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize]
        as? NSNumber
    let ceiling = CageImagePlan.ceilingBytes(projectBytes: byteCount, freeBytes: free?.uint64Value)
    let first = createMountedDiskBody(ceiling: ceiling, image: image, mountPoint: mountPoint, token: token)
    switch first {
    case .mounted(let disk): return .success(disk)
    case .failed: return .failure(.workspaceInodeBoundaryFailed)
    case .createExited: break
    }
    if blockingWorkIsCancelled() { return .failure(.workspaceInodeBoundaryFailed) }
    usleep(100_000)
    guard diskImageUnlinkWithinCopyClock(image) != nil,
        case .mounted(let disk) = createMountedDiskBody(
            ceiling: ceiling, image: image, mountPoint: mountPoint, token: token
        )
    else { return .failure(.workspaceInodeBoundaryFailed) }
    return .success(disk)
}

private enum MountAttempt {
    case mounted(MountedDisk)
    /// `hdiutil create` exited nonzero in time and its partial image is
    /// unlinked. No disk was published, so one retry is safe.
    case createExited
    /// A helper timed out, or an attach ran and its disk may still appear. A
    /// retry would stack another full deadline or a second disk.
    case failed
}

private func createMountedDiskBody(
    ceiling: UInt64,
    image: String,
    mountPoint: String,
    token: String
) -> MountAttempt {
    // Productive builds need headroom the project itself does not predict:
    // `.build`, `node_modules`, and `target` routinely exceed the source
    // tree by orders of magnitude. A sparse image makes the ceiling cheap
    // (blocks allocate on write), so `CageImagePlan.ceilingBytes` sizes for
    // real builds, bounded by the free space (7.5). Disk-backed always: a
    // build-sized ram disk would pin gigabytes of RAM per workspace.
    let megabytes = CageImagePlan.megabytes(ceiling)
    let clock = DiskImageCancelClock()
    let created = runTool(
        [
            "/usr/bin/hdiutil", "create", "-size", "\(megabytes)m",
            "-fs", "Case-sensitive HFS+",
            "-volname", "rv\(token.prefix(8))", "-type", "SPARSE", "-quiet", image,
        ],
        honorCancellation: true,
        clock: clock
    )
    guard created.status == 0 else {
        WorkspaceBoundaryFaults.note(.createImage, timedOut: created.timedOut)
        let mayRetry = DiskHelperRetry.afterCreate(timedOut: created.timedOut) {
            diskImageUnlinkWithinCopyClock(image) != nil
        }
        return mayRetry ? .createExited : .failed
    }
    // `-nomount` plus a direct mount_hfs of the HFS slice: attaching
    // with a mountpoint asks DiskArbitration to mount, which wedges when
    // the daemon is unresponsive. Owners stay honored, matching the old
    // `-owners on` attach.
    let attached = runTool(
        ["/usr/bin/hdiutil", "attach", "-nomount", "-plist", image],
        honorCancellation: true,
        clock: clock
    )
    // From here a disk may be published. A detach that exits 0 is not proof
    // it is gone, so every failure below leaves the image file for a later
    // cleanup and is `.failed`.
    //
    // `hdiutil detach` takes the published device, never the image path.
    // Resolve it from the attach plist when one was printed.
    func detachPublishedDevice(deadline: TimeInterval) {
        guard let device = DiskImageCancelBudget.detachTargetWhenPlistMissesDisk(
            plistStdout: attached.stdout
        ) else { return }
        _ = runTool(
            DiskImageCancelBudget.detachArguments(device: device),
            honorCancellation: false,
            deadline: deadline,
            clock: clock
        )
    }
    guard attached.status == 0 else {
        WorkspaceBoundaryFaults.note(.attachImage, timedOut: attached.timedOut || attached.helperStillAlive)
        // A parked attach can still publish. Do not detach it.
        if attached.helperStillAlive == false {
            detachPublishedDevice(deadline: DiskImageCancelBudget.preemptCleanup)
        }
        return .failed
    }
    guard let disk = diskDevice(inPlist: attached.stdout) else {
        WorkspaceBoundaryFaults.note(.attachImage)
        detachPublishedDevice(deadline: DiskImageCancelBudget.detachCap)
        return .failed
    }
    guard let slice = hfsSliceDevice(inPlist: attached.stdout), blockingWorkIsCancelled() == false else {
        if blockingWorkIsCancelled() == false { WorkspaceBoundaryFaults.note(.attachImage) }
        _ = detachWorkspaceDisk(disk, mountPoint: nil)
        return .failed
    }
    let mounted = runTool(
        ["/sbin/mount_hfs", "-o", "nobrowse,nodev,nosuid", slice, mountPoint],
        honorCancellation: true,
        clock: clock
    )
    guard mounted.status == 0 else {
        WorkspaceBoundaryFaults.note(.mountImage, timedOut: mounted.timedOut)
        _ = detachWorkspaceDisk(disk, mountPoint: mountPoint)
        return .failed
    }
    return .mounted(MountedDisk(disk: disk, imagePath: image))
}

/// `system-entities` from `hdiutil attach -plist` output as typed values.
/// Plist XML carries only JSON-shaped values here (strings, booleans,
/// arrays, dicts); malformed XML or anything outside that shape fails
/// closed to nil.
func systemEntities(inPlist stdout: String) -> [JSONValue]? {
    guard let data = stdout.data(using: .utf8),
        let root = try? PropertyListDecoder().decode(JSONValue.self, from: data)
    else { return nil }
    return root["system-entities"]?.asArray
}

private func diskDevice(inPlist stdout: String) -> String? {
    guard let entities = systemEntities(inPlist: stdout) else { return nil }
    let devices = entities.compactMap { $0["dev-entry"]?.string }
    // Whole disk (`/dev/disk4`), never a slice (`/dev/disk4s1`).
    if let whole = devices.first(where: { DiskImageCancelBudget.wholeDiskDevice($0) == $0 }) {
        return whole
    }
    return devices.lazy.compactMap { DiskImageCancelBudget.wholeDiskDevice($0) }.first
}
#endif
