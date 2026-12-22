#if os(macOS)
import Foundation
import enum RVDomain.PathText

/// `<parent>/.rv-saved-<token>.rv-orphan` names the workspace a hidden
/// saved tree belongs to. Establish writes it before the project is
/// renamed aside, so a host killed anywhere before its `.created` journal
/// record still leaves a trail; the supervisor retires it once that record
/// lands, and the journal owns recovery from then on.
func orphanMarkerPath(forSaved savedPath: String) -> String {
    savedPath + ".rv-orphan"
}

func writeOrphanMarker(savedPath: String, workspacePath: String) -> Bool {
    FileManager.default.createFile(
        atPath: orphanMarkerPath(forSaved: savedPath),
        contents: Data((workspacePath + "\n").utf8)
    )
}

func retireOrphanMarker(savedPath: String) {
    try? FileManager.default.removeItem(atPath: orphanMarkerPath(forSaved: savedPath))
}

/// Rename the hidden tree back onto the workspace. When the rename cannot
/// be confirmed (mount still up, name occupied), the marker stays so the
/// next establish for that workspace finds it via `recoverOrphanedSavedTree`.
/// Both paths live on the host parent filesystem, like `renamePath` itself.
func restoreSavedOrMarkOrphan(savedPath: String, workspacePath: String) {
    if renamePath(savedPath, workspacePath) {
        retireOrphanMarker(savedPath: savedPath)
        return
    }
    _ = writeOrphanMarker(savedPath: savedPath, workspacePath: workspacePath)
}

enum OrphanedSavedRecovery: Equatable, Sendable {
    case none
    case restored
    case blocked
}

/// Why a hidden project stayed hidden, as rvd's log says it.
enum OrphanedSavedBlock: String, Equatable, Sendable {
    case unreadableParent = "its parent folder can't be read"
    case ambiguousMarkers = "more than one saved copy claims it"
    case occupied = "something else is at its name"
    case stillMounted = "the box's disk did not detach"
    case notRenamed = "its saved copy could not be moved back"
}

/// Find a `.rv-saved-*` sibling whose orphan marker names this workspace
/// and put it back. A marker whose saved tree is gone is stale and retired.
/// When the workspace name is the mount of the marker's own image (a host
/// killed between mount and `.created`), that image is detached first, also
/// when the volume is still empty (killed before the copy): it looks like
/// an empty folder, but nothing can be renamed onto a mount. The image file
/// stays. Blocked when the marker is ambiguous, the workspace
/// name holds any other non-empty directory (never clobber), or the parent
/// cannot be listed: an orphan that cannot be ruled out fails closed.
/// `blocked` hears which.
func recoverOrphanedSavedTree(
    at workspacePath: String,
    detachMarkedMount: (_ workspacePath: String, _ token: String) -> Bool = detachMarkedWorkspaceMount,
    isMounted: (_ workspacePath: String) -> Bool = { WorkspaceMountUsers.mountedDevice($0) != nil },
    blocked: (OrphanedSavedBlock) -> Void = { _ in }
) -> OrphanedSavedRecovery {
    func stop(_ why: OrphanedSavedBlock) -> OrphanedSavedRecovery {
        blocked(why)
        return .blocked
    }
    let parent = PathText.deletingLastComponent(workspacePath)
    guard let names = try? FileManager.default.contentsOfDirectory(atPath: parent) else {
        return stop(.unreadableParent)
    }
    var matches: [String] = []
    // A marker is found through its own name too: its saved tree may be gone.
    let savedNames = Set(names.filter { $0.hasPrefix(".rv-saved-") }.map { name in
        name.hasSuffix(".rv-orphan") ? String(name.dropLast(".rv-orphan".count)) : name
    })
    for name in savedNames.sorted() {
        let savedPath = (parent as NSString).appendingPathComponent(name)
        guard let text = try? String(
            contentsOfFile: orphanMarkerPath(forSaved: savedPath),
            encoding: .utf8
        ) else { continue }
        guard sameWorkspacePath(text.trimmingCharacters(in: .whitespacesAndNewlines), workspacePath) else { continue }
        guard FileManager.default.fileExists(atPath: savedPath) else {
            retireOrphanMarker(savedPath: savedPath)
            continue
        }
        matches.append(savedPath)
    }
    guard let savedPath = matches.first else { return .none }
    guard matches.count == 1 else { return stop(.ambiguousMarkers) }
    var occupied = ObjCBool(false)
    if FileManager.default.fileExists(atPath: workspacePath, isDirectory: &occupied) {
        guard occupied.boolValue else { return stop(.occupied) }
        let mounted = isMounted(workspacePath)
        if mounted || directoryIsEmpty(workspacePath) == false {
            let token = String(PathText.lastComponent(savedPath).dropFirst(".rv-saved-".count))
            guard detachMarkedMount(workspacePath, token), isMounted(workspacePath) == false else {
                return stop(mounted ? .stillMounted : .occupied)
            }
            guard directoryIsEmpty(workspacePath) else { return stop(.occupied) }
        }
    }
    guard renamePath(savedPath, workspacePath) else { return stop(.notRenamed) }
    retireOrphanMarker(savedPath: savedPath)
    return .restored
}

private func directoryIsEmpty(_ path: String) -> Bool {
    ((try? FileManager.default.contentsOfDirectory(atPath: path)) ?? [""]).isEmpty
}

/// Detach the rv image mounted at `workspacePath` only when it is
/// `rv-inode-<token>.sparseimage`, the image the marker's establish made.
/// Anything else mounted there is left alone.
func detachMarkedWorkspaceMount(_ workspacePath: String, token: String) -> Bool {
    guard let data = WorkspaceHosts.hdiutilInfo(),
        let images = AttachedWorkspaceImage.parse(hdiutilInfo: data, mounts: WorkspaceHosts.mountTable()),
        let mount = images.first(where: {
            workspaceImageToken($0.imagePath) == token
                && $0.mountPoint.map(resolvedMountPath) == resolvedMountPath(workspacePath)
        }),
        let device = mount.device
    else { return false }
    return detachWorkspaceDisk(wholeDisk(device), mountPoint: workspacePath)
}

/// The token establish shares between `.rv-saved-<token>` and its image.
func workspaceImageToken(_ imagePath: String) -> String? {
    guard AttachedWorkspaceImage.isWorkspaceImage(imagePath) else { return nil }
    let name = PathText.lastComponent(imagePath)
    return String(name.dropFirst("rv-inode-".count).dropLast(".sparseimage".count))
}

/// Whether an orphan marker beside `workspacePath` claims this image, so
/// the next establish will detach it and put the project back.
func orphanMarkerClaims(imagePath: String, workspacePath: String) -> Bool {
    guard let token = workspaceImageToken(imagePath) else { return false }
    let parent = PathText.deletingLastComponent(workspacePath)
    let saved = (parent as NSString).appendingPathComponent(".rv-saved-\(token)")
    guard let text = try? String(contentsOfFile: orphanMarkerPath(forSaved: saved), encoding: .utf8) else {
        return false
    }
    return sameWorkspacePath(text.trimmingCharacters(in: .whitespacesAndNewlines), workspacePath)
}

/// A marker records the path its establish was given, which may be `/tmp/…`
/// while the kernel's mount table says `/private/tmp/…`. Both name one
/// folder when their parents resolve to the same directory. The parent is
/// resolved, not the path: the path itself may be a mount, or missing.
func sameWorkspacePath(_ lhs: String, _ rhs: String) -> Bool {
    func canonical(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        let parent = resolvedMountPath(PathText.deletingLastComponent(standard))
        return (parent as NSString).appendingPathComponent(PathText.lastComponent(standard))
    }
    return lhs == rhs || canonical(lhs) == canonical(rhs)
}

/// `/dev/disk20s2` → `/dev/disk20`: detach takes the whole image.
func wholeDisk(_ device: String) -> String {
    guard let range = device.range(of: #"s[0-9]+$"#, options: .regularExpression) else { return device }
    return String(device[..<range.lowerBound])
}

/// A path with symlinks resolved, or standardized when it does not exist.
func resolvedMountPath(_ path: String) -> String {
    guard let real = realpath(path, nil) else { return (path as NSString).standardizingPath }
    defer { free(real) }
    return String(cString: real)
}

#endif
