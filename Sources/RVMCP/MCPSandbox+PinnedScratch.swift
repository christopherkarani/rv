#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVIsolation
import Synchronization

extension MCPSandbox {
    /// Opens `path` without following a symlink. The caller creates children
    /// with `mkdirat` on this descriptor, so a later rename of the path does
    /// not redirect the leaf.
    final class HeldDirectory {
        let fd: Int32
        let device: UInt64
        let inode: UInt64

        init?(path: String) {
            let opened = unsafe open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)  // unsafe: open gets the path as a C string; fstat writes the local `info`.
            guard opened >= 0 else { return nil }
            var info = stat()
            guard unsafe fstat(opened, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                close(opened)
                return nil
            }
            fd = opened
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
        }

        deinit { close(fd) }

        func stillChecked() -> Bool {
            var info = stat()
            guard unsafe fstat(fd, &info) == 0 else { return false }  // unsafe: fstat writes the local `info`.
            return UInt64(info.st_dev) == device && UInt64(info.st_ino) == inode
        }
    }

    /// Ancestors held before a scratch leaf is created. A later rename of one
    /// of those directories does not redirect `mkdirat`.
    struct PinnedScratch {
        var directories: [HeldDirectory]
        var missing: [String]
    }

    /// Open every existing ancestor of `path` with `O_NOFOLLOW`. A symlink in
    /// the chain is not a directory this can hold.
    static func pinExistingAncestors(_ path: String) -> PinnedScratch? {
        guard path.hasPrefix("/") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let root = HeldDirectory(path: "/") else { return nil }
        var directories = [root]
        var built = ""
        for (index, part) in parts.enumerated() {
            built += "/" + part
            var info = stat()
            if unsafe lstat(built, &info) != 0 {  // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
                guard errno == ENOENT else { return nil }
                return PinnedScratch(directories: directories, missing: Array(parts[index...]))
            }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFLNK { return nil }
            guard kind == S_IFDIR, let held = HeldDirectory(path: built) else { return nil }
            directories.append(held)
        }
        return PinnedScratch(directories: directories, missing: [])
    }

    /// Creates `path` by holding a descriptor for every ancestor. `O_NOFOLLOW`
    /// applies to each component, so swapping `~/Library` (the parent of the
    /// checked Caches directory) cannot `mkdirat` the leaf into the project.
    static func createCheckedDirectory(_ path: String) -> Bool {
        guard let pinned = pinExistingAncestors(path) else { return false }
        return createPinned(path, pinned: pinned)
    }

    /// `mkdirat` on the held ancestors. If a component's inode is no longer
    /// the one that was pinned, the path points at another directory: do not
    /// create the leaf. `afterAncestorMatch` runs once the openat walk has
    /// matched those inodes and before the leaf is created. A rename of the
    /// path string after that match must not mkdirat onto the old inode or
    /// return true: the profile allows the path string only when this returns
    /// true.
    static func createPinned(
        _ path: String, pinned: PinnedScratch, afterAncestorMatch: (() -> Void)? = nil
    ) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let existingCount = parts.count - pinned.missing.count
        guard existingCount == pinned.directories.count - 1, let last = pinned.directories.last, last.stillChecked()
        else { return false }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = unsafe open("/", flags)  // unsafe: open/openat get each component as a C string inside withCString; fstat writes locals.
        guard root >= 0 else { return false }
        var opened = [root]
        defer { opened.forEach { close($0) } }
        var rootInfo = stat()
        guard unsafe fstat(root, &rootInfo) == 0,
            UInt64(rootInfo.st_dev) == pinned.directories[0].device,
            UInt64(rootInfo.st_ino) == pinned.directories[0].inode
        else { return false }
        var current = root
        if existingCount > 0 {
            for index in 0..<existingCount {
                let next = parts[index].withCString { unsafe openat(current, $0, flags) }
                guard next >= 0 else { return false }
                opened.append(next)
                var info = stat()
                guard unsafe fstat(next, &info) == 0 else { return false }
                let held = pinned.directories[index + 1]
                if UInt64(info.st_dev) != held.device || UInt64(info.st_ino) != held.inode {
                    return false
                }
                current = next
            }
        }
        var parent = stat()
        guard unsafe fstat(current, &parent) == 0,
            UInt64(parent.st_dev) == last.device,
            UInt64(parent.st_ino) == last.inode,
            last.stillChecked()
        else { return false }
        let existingPath = existingCount == 0 ? "/" : "/" + parts.prefix(existingCount).joined(separator: "/")
        let watchedBefore = watchedRootIdentities(path)
        afterAncestorMatch?()
        guard pathStillNames(existingPath, held: last) else { return false }
        guard watchedRootIdentities(path) == watchedBefore else { return false }
        guard createMissing(pinned.missing, parent: current) else { return false }
        guard pathStillNames(existingPath, held: last) else {
            removeCreated(pinned.missing, parent: current)
            return false
        }
        guard confirmLeafParent(pinned.missing, parent: current, held: last), last.stillChecked(),
            pathStillNames(existingPath, held: last)
        else {
            removeCreated(pinned.missing, parent: current)
            return false
        }
        rememberLeafIdentity(path)
        return true
    }

    /// `Library/Caches`, `~/.npm`, and `~/.cache`. The profile allows writes
    /// under all three, by path, for the server's whole life. Creation and
    /// `profile` check only that each path still names the entry it named
    /// when the scratch was created, so a root swapped for another directory
    /// or a symlink is refused. Nothing under a root is read: a directory
    /// moved under one is writable to the cage whenever the move happens,
    /// so a check during the milliseconds of creation stops nothing the same
    /// move a second later would not do. A symlink under a root reaches
    /// nothing outside it, because Seatbelt authorizes the resolved path.
    private static func watchedWritableRoots(_ scratch: String) -> [String] {
        guard let marker = scratch.range(of: "/Library/Caches/") else { return [] }
        let home = String(scratch[..<marker.lowerBound])
        return [home + "/Library/Caches", home + "/.npm", home + "/.cache"]
    }

    /// What one watched root's path names, read with `lstat`: a symlink is
    /// its own entry, never followed. Kind, device and inode only, since
    /// writes under a root change its link count and timestamps all the
    /// time. A read that fails other than with `ENOENT` carries a fresh
    /// token, so it equals no other read and the caller refuses.
    enum RootIdentity: Equatable {
        case absent
        case entry(kind: UInt32, device: UInt64, inode: UInt64)
        case unreadable(UUID)
    }

    /// One `lstat` per root: three for any scratch under `Library/Caches`.
    private static func watchedRootIdentities(_ scratch: String) -> [RootIdentity] {
        watchedWritableRoots(scratch).map { root in
            var info = stat()
            guard unsafe lstat(root, &info) == 0 else { return errno == ENOENT ? .absent : .unreadable(UUID()) }  // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
            return .entry(
                kind: UInt32(info.st_mode & S_IFMT), device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
        }
    }

    struct AncestorPin: Equatable {
        var device: UInt64
        var inode: UInt64
    }

    struct LeafIdentity: Equatable {
        var present: Bool
        var device: UInt64
        var inode: UInt64
        var parentDevice: UInt64
        var parentInode: UInt64
        /// Parent, then each directory above it. Moving `rv-mcp` together
        /// with the leaf keeps those two inodes and changes `Caches`.
        var ancestors: [AncestorPin]
        /// What `~/Library/Caches`, `~/.npm`, and `~/.cache` named when the
        /// leaf was recorded. `profile` reads them again.
        var watched: [RootIdentity]
    }

    private static let leafRecords = Mutex<[String: LeafIdentity]>([:])

    static func leafIdentity(_ path: String) -> LeafIdentity {
        var info = stat()
        guard unsafe lstat(path, &info) == 0 else {  // unsafe: lstat gets each path as a C string and a pointer to a local stat.
            return LeafIdentity(
                present: false, device: 0, inode: 0, parentDevice: 0, parentInode: 0,
                ancestors: [], watched: [])
        }
        var parentInfo = stat()
        let parent = parentDirectory(path)
        let parentOK = unsafe lstat(parent, &parentInfo) == 0
        return LeafIdentity(
            present: true, device: UInt64(info.st_dev), inode: UInt64(info.st_ino),
            parentDevice: parentOK ? UInt64(parentInfo.st_dev) : 0,
            parentInode: parentOK ? UInt64(parentInfo.st_ino) : 0,
            ancestors: ancestorPins(parent),
            watched: watchedRootIdentities(path))
    }

    private static func ancestorPins(_ path: String) -> [AncestorPin] {
        var pins: [AncestorPin] = []
        var current = path
        while true {
            var info = stat()
            if unsafe lstat(current, &info) == 0 {  // unsafe: lstat gets the path as a C string and a pointer to the local `info`.
                pins.append(AncestorPin(device: UInt64(info.st_dev), inode: UInt64(info.st_ino)))
            } else {
                pins.append(AncestorPin(device: 0, inode: 0))
            }
            if current == "/" { break }
            current = parentDirectory(current)
        }
        return pins
    }

    private static func rememberLeafIdentity(_ path: String) {
        let identity = leafIdentity(path)
        leafRecords.withLock { $0[path] = identity }
    }

    static func createdLeafIdentity(_ path: String) -> LeafIdentity? {
        leafRecords.withLock { $0[path] }
    }

    /// The path string still names the directory the walk opened. Each
    /// component is opened with `O_NOFOLLOW`, so a symlink planted on an
    /// ancestor (`~/Library` → project) is not the pinned Caches inode.
    /// `lstat` of the final path would follow that ancestor. A project moved
    /// onto `~/Library/Caches` has a different inode.
    static func pathStillNames(_ path: String, held: HeldDirectory) -> Bool {
        guard path.hasPrefix("/") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let root = unsafe open("/", flags)  // unsafe: open/openat get each component as a C string inside withCString; fstat writes the local `info`.
        guard root >= 0 else { return false }
        var current = root
        var opened = [root]
        defer { opened.forEach { close($0) } }
        for part in parts {
            let next = part.withCString { unsafe openat(current, $0, flags) }
            guard next >= 0 else { return false }
            opened.append(next)
            current = next
        }
        var info = stat()
        guard unsafe fstat(current, &info) == 0 else { return false }
        return UInt64(info.st_dev) == held.device && UInt64(info.st_ino) == held.inode
    }

    /// Remove a suffix this call created on `parent` after the path string
    /// stopped naming that directory. The leaf must not stay in the directory
    /// that was renamed away.
    static func removeCreated(_ parts: [String], parent: Int32) {
        guard parts.isEmpty == false else { return }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = parent
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for part in parts {
            let next = part.withCString { unsafe openat(current, $0, flags) }  // unsafe: openat/unlinkat get each component as a C string inside withCString.
            guard next >= 0 else { return }
            opened.append(next)
            current = next
        }
        for index in parts.indices.reversed() {
            let directory = index == 0 ? parent : opened[index - 1]
            _ = parts[index].withCString { unsafe unlinkat(directory, $0, AT_REMOVEDIR) }  // unsafe: openat/unlinkat get each component as a C string inside withCString.
        }
    }

    /// The new leaf's parent is the pinned directory, or a directory this call
    /// created from that descriptor. A longer missing suffix is walked. It is
    /// not treated as already checked. A name that existed before `mkdirat`
    /// is not the leaf.
    static func confirmLeafParent(_ missing: [String], parent: Int32, held: HeldDirectory) -> Bool {
        guard missing.isEmpty == false else { return true }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = parent
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        var info = stat()
        guard unsafe fstat(current, &info) == 0,  // unsafe: openat gets each component as a C string inside withCString; fstat writes locals.
            UInt64(info.st_dev) == held.device,
            UInt64(info.st_ino) == held.inode
        else { return false }
        for part in missing {
            let next = part.withCString { unsafe openat(current, $0, flags) }
            guard next >= 0 else { return false }
            opened.append(next)
            var child = stat()
            guard unsafe fstat(next, &child) == 0, (child.st_mode & S_IFMT) == S_IFDIR else { return false }
            if UInt64(child.st_dev) == held.device && UInt64(child.st_ino) == held.inode {
                return false
            }
            current = next
        }
        return held.stillChecked()
    }

    /// `mkdirat` the missing suffix on a descriptor already opened with
    /// `O_NOFOLLOW`. A name that already exists was planted after the pin,
    /// including the project moved onto that component. A symlink swapped in
    /// for a missing name is not followed.
    static func createMissing(_ parts: [String], parent: Int32) -> Bool {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = parent
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for part in parts {
            var existing = stat()
            let present = part.withCString { unsafe fstatat(current, $0, &existing, AT_SYMLINK_NOFOLLOW) }  // unsafe: fstatat/mkdirat/openat get each component as a C string inside withCString, and fstatat the local `existing`.
            if present == 0 { return false }
            let created = part.withCString { unsafe mkdirat(current, $0, mode_t(0o700)) }
            if created != 0 { return false }
            let next = part.withCString { unsafe openat(current, $0, flags) }
            guard next >= 0 else { return false }
            opened.append(next)
            current = next
        }
        return true
    }

    /// `mkdirat` each component on `held`. The leaf's parent is that
    /// descriptor (or a directory created from it), and the checked inode
    /// must be unchanged when the leaf is created.
    static func createRelative(_ parts: [String], holding held: HeldDirectory) -> Bool {
        guard held.stillChecked() else { return false }
        var current = held.fd
        var opened: [Int32] = []
        defer { opened.forEach { close($0) } }
        for (index, part) in parts.enumerated() {
            let created = part.withCString { unsafe mkdirat(current, $0, mode_t(0o700)) }  // unsafe: mkdirat/openat get each component as a C string inside withCString; fstat writes the local `parent`.
            if created != 0 && errno != EEXIST { return false }
            guard held.stillChecked() else { return false }
            let next = part.withCString { unsafe openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard next >= 0 else { return false }
            if index + 1 == parts.count {
                var parent = stat()
                guard unsafe fstat(current, &parent) == 0 else {  // unsafe: mkdirat/openat get each component as a C string inside withCString; fstat writes the local `parent`.
                    close(next)
                    return false
                }
                if current == held.fd {
                    guard UInt64(parent.st_dev) == held.device, UInt64(parent.st_ino) == held.inode else {
                        close(next)
                        return false
                    }
                }
            }
            opened.append(next)
            current = next
        }
        return held.stillChecked()
    }
}
