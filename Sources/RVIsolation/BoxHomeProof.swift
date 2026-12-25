import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Whether everything the agents did in a box's VM came home. Only then may
/// a landing say the Mac holds all the box held (``BoxLandedSettle``), which
/// lets the next start revert or remove what only the VM has.
///
/// The agents' edits live on the VM's own disk. They reach the Mac as an
/// archive the holder leaves when an agent ends, and rv applies it to the
/// box volume. Either step can fail or never happen: a full disk, a tar
/// error, a VM that crashed, a holder stopped part-way. So nothing counts
/// as home on a missing failure note; three files must agree:
///
/// - `session`: a new token, written by the holder before every agent
///   starts (and before `rv undo` changes the tree).
/// - `tree.session`: that token again, once an archive taken with no other
///   agent in the box is in place.
/// - `home`: that token again, once rv applied such an archive whole.
///
/// A token that is missing, unreadable or older than the newest agent reads
/// as "not home", and the VM's disk keeps the work for the next start.
///
/// Compiled into two modules like `BoxProjectVM.swift`:
/// `Packages/rv-microvm/Sources/RVMicroVMCore/BoxHomeProof.swift` is a
/// symlink to this file.
package enum BoxHomeProof {
    // MARK: The holder

    /// Before an agent starts, or a turn changes the tree: nothing that came
    /// home so far covers it. False when rv could not record that (the
    /// agent must not start then).
    package static func agentStarts(layout: BoxProjectVMLayout) -> Bool {
        if mkdir(layout.homecoming, 0o700) != 0, errno != EEXIST { return false }
        let token = (0..<2).map { _ in
            let half = String(UInt64.random(in: 0...UInt64.max), radix: 16)
            return String(repeating: "0", count: 16 - half.count) + half
        }.joined()
        // A failed write keeps the older token. Nothing starts then, so it
        // still names the newest agent, whose work may yet be in the VM.
        return write(token, to: layout.homecomingSession)
    }

    /// The newest agent start's token; nil when there was none.
    package static func session(layout: BoxProjectVMLayout) -> String? { read(layout.homecomingSession) }

    /// The archive in place was taken after every agent of `session` ended.
    /// `session` was read before the archive was begun.
    package static func exported(layout: BoxProjectVMLayout, session: String) {
        _ = write(session, to: layout.homecomingWhole)
    }

    /// Whether the newest agent start's work has left the VM: its archive
    /// waits, or came home.
    package static func isExported(layout: BoxProjectVMLayout, session: String) -> Bool {
        read(layout.homecomingWhole) == session || read(layout.homecomingHome) == session
    }

    // MARK: rv

    /// What the waiting archive covers; nil when it may miss an agent's
    /// work. Read before the archive is claimed: a newer archive holds what
    /// an older one did. The token stays beside the claimed archive until
    /// ``dropClaim(layout:)``, for whoever goes on after an rv that died.
    package static func claimExported(layout: BoxProjectVMLayout) -> String? {
        _ = rename(layout.homecomingWhole, layout.homecomingClaimedWhole)
        return read(layout.homecomingClaimedWhole)
    }

    /// The claimed archive came home, can't, or is older than the VM's disk.
    package static func dropClaim(layout: BoxProjectVMLayout) {
        unlink(layout.homecomingClaimed)
        unlink(layout.homecomingClaimedWhole)
    }

    /// The archive that covered `session` is in the box volume, whole.
    package static func cameHome(layout: BoxProjectVMLayout, session: String) {
        _ = write(session, to: layout.homecomingHome)
    }

    /// The newest session's token when all its work came home; nil otherwise.
    package static func home(layout: BoxProjectVMLayout) -> String? {
        guard let session = session(layout: layout), read(layout.homecomingHome) == session else { return nil }
        return session
    }

    /// An agent ran in the VM and its work is not known to be home.
    package static func isOutstanding(layout: BoxProjectVMLayout) -> Bool {
        session(layout: layout) != nil && home(layout: layout) == nil
    }

    // MARK: Token files

    /// 32 lowercase hex digits; nil for anything else, never through a link.
    package static func read(_ path: String) -> String? {
        let file = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        defer { close(file) }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        // A folder, a device or a failed read is no token.
        guard let token = try? handle.read(upToCount: 33), token.count == 32 else { return nil }
        guard token.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return String(decoding: token, as: UTF8.self)
    }

    /// Whole or not at all, and on the disk before this returns: a Mac that
    /// loses power must not come back with an older token.
    package static func write(_ token: String, to path: String) -> Bool {
        let temporary = path + ".\(getpid()).\(UInt32.random(in: 0...UInt32.max)).new"
        let file = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { return false }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
        let written = (try? handle.write(contentsOf: Data(token.utf8))) != nil
        let kept = written && fsync(file) == 0
        guard close(file) == 0, kept, rename(temporary, path) == 0 else {
            unlink(temporary)
            return false
        }
        // The rename is on the disk once its folder is. A failure counts: the
        // older token may come back after a crash.
        guard let slash = path.lastIndex(of: "/") else { return false }
        let folder = open(String(path[..<slash]), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard folder >= 0 else { return false }
        defer { close(folder) }
        // EINVAL: a file system that has no sync for folders.
        return fsync(folder) == 0 || errno == EINVAL
    }
}

extension BoxProjectVMLayout {
    /// The newest agent start's token (``BoxHomeProof``).
    package var homecomingSession: String { "\(homecoming)/session" }
    /// The token the waiting archive covers.
    package var homecomingWhole: String { "\(homecoming)/tree.session" }
    /// The archive rv is bringing home, and the token it covers. An rv that
    /// died leaves both to the next one.
    package var homecomingClaimed: String { "\(homecoming)/tree.claimed" }
    package var homecomingClaimedWhole: String { "\(homecoming)/tree.claimed.session" }
    /// The token whose work all came home.
    package var homecomingHome: String { "\(homecoming)/home" }
}
