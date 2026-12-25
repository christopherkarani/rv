#if os(macOS) || os(Linux)
/// Identity of one workspace name, captured before the contained process runs.
struct WorkspaceInodeStamp: Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
    var linkCount: UInt64
    var kind: Kind

    enum Kind: Equatable, Sendable {
        case directory
        case regular
        case symlink
    }
}

enum WorkspacePublishDecision: Equatable, Sendable {
    /// The saved inode is still the one captured before launch. Write it.
    case update
    /// The agent created a name. Create a new inode. Never attach an existing one.
    case create
    /// The agent removed a name whose inode is still the captured one.
    case remove
    /// A name the snapshot does not own. Do not unlink it.
    case leave
    /// The saved name is a different inode, or a file's link count changed.
    case reject
}

/// Whether copy-back may treat `live` as the captured inode.
///
/// A directory's link count is the number of names inside it. On APFS that
/// includes files and symlinks, not only subdirectories. Publish adds and
/// removes those names, so the count is not directory identity. A regular
/// file or symlink whose link count changed has another name, and writing
/// or unlinking it would touch that other name.
func workspaceInodeAcceptableForPublish(
    captured: WorkspaceInodeStamp,
    live: WorkspaceInodeStamp
) -> Bool {
    guard captured.device == live.device,
        captured.inode == live.inode,
        captured.kind == live.kind
    else {
        return false
    }
    switch captured.kind {
    case .directory:
        return true
    case .regular, .symlink:
        return captured.linkCount == live.linkCount
    }
}

/// Publishing rule for one relative path.
///
/// `workspaceInodeAcceptableForPublish` is the authority check. A hard link
/// planted on the hidden original tree fails it and must not be written or
/// unlinked.
///
/// Publish is resumable after a clock-stopped partial pass. A name an
/// earlier pass already removed stays removed (`.leave` off-volume, and
/// a saved-missing name on-volume is created fresh, touching no existing
/// inode). A name an earlier pass already created (no snapshot stamp,
/// saved inode present with no alias) is updated in place; `updateSaved`
/// re-verifies that live stamp at write time. An aliased saved inode
/// (link count above one for a file or symlink) still rejects.
func workspacePublishDecision(
    snapshot: WorkspaceInodeStamp?,
    saved: WorkspaceInodeStamp?,
    onVolume: Bool
) -> WorkspacePublishDecision {
    if onVolume {
        switch (snapshot, saved) {
        case (let captured?, let live?)
            where workspaceInodeAcceptableForPublish(captured: captured, live: live):
            return .update
        case (_, nil):
            return .create
        case (nil, let live?)
            where live.kind == .directory || live.linkCount == 1:
            return .update
        default:
            return .reject
        }
    }
    switch (snapshot, saved) {
    case (let captured?, let live?)
        where workspaceInodeAcceptableForPublish(captured: captured, live: live):
        return .remove
    case (_, nil), (nil, .some):
        return .leave
    default:
        return .reject
    }
}

/// Device and inode of one stamp, the identity case handling compares.
struct WorkspaceInodeKey: Hashable, Sendable {
    var device: UInt64
    var inode: UInt64

    init(_ stamp: WorkspaceInodeStamp) {
        device = stamp.device
        inode = stamp.inode
    }
}

/// Snapshot name for every inode exactly one name owns. An inode two names
/// share is left out, so it can never be taken for a case-only rename.
func workspaceUniqueInodeOwners(_ stamps: [String: WorkspaceInodeStamp]) -> [WorkspaceInodeKey: String] {
    var owners: [WorkspaceInodeKey: String] = [:]
    var shared = Set<WorkspaceInodeKey>()
    for (relative, stamp) in stamps {
        let key = WorkspaceInodeKey(stamp)
        if owners.updateValue(relative, forKey: key) != nil { shared.insert(key) }
    }
    for key in shared { owners[key] = nil }
    return owners
}

/// Move the stamp at `origin`, and every stamp under it when it is a
/// directory, to the spelling `relative`. `owners` follows the move.
func workspaceRespellStamps(
    from origin: String,
    to relative: String,
    stamps: inout [String: WorkspaceInodeStamp],
    owners: inout [WorkspaceInodeKey: String]
) {
    var moves: [(old: String, new: String)] = [(origin, relative)]
    if stamps[origin]?.kind == .directory {
        let originParts = origin.split(separator: "/")
        for key in stamps.keys {
            let parts = key.split(separator: "/")
            guard parts.count > originParts.count, parts.starts(with: originParts) else { continue }
            moves.append((key, relative + "/" + parts.dropFirst(originParts.count).joined(separator: "/")))
        }
    }
    for move in moves {
        guard let stamp = stamps.removeValue(forKey: move.old) else { continue }
        stamps[move.new] = stamp
        let key = WorkspaceInodeKey(stamp)
        if owners[key] == move.old { owners[key] = move.new }
    }
}

/// What became of a rejected workspace's image.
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
#endif
