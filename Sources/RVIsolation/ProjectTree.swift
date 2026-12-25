#if os(Linux)
import CRVLinux
import Glibc
import RVIsolationCore

/// A name of the project that its copy does not hold, and why.
struct ProjectLeftOut: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// A socket, pipe or device.
        case special
        /// Mounted into the project from elsewhere.
        case otherFileSystem
        case unreadable
        /// Not text, or two names that read the same.
        case name
    }

    var relative: String
    var reason: Reason
}

/// Why a walk of the project or its copy ended early.
enum ProjectTreeError: Error, Equatable {
    case cancelled
    case tooDeep(String)
    case diskFull
    /// The call that failed gave this error number.
    case failed(String, Int32)
}

/// Reading and removing folder trees by descriptor, never through a link.
/// Every name rv leaves out of a copy is left out here, for the copy and the
/// walks that compare it with the project later alike.
enum ProjectTree {
    /// One name in a folder, as listed.
    struct Entry {
        var name: String
        var stamp: ProjectFileStamp
    }

    struct Listing {
        var entries: [Entry] = []
        var leftOut: [(name: String, reason: ProjectLeftOut.Reason)] = []
        var buildFolders: [String] = []
        var isOtherCheckout = false
    }

    /// A name, and the folder it is in, open.
    struct Place: ~Copyable {
        let folder: OwnedDescriptor
        let name: String

        var info: stat? { ProjectTree.info(name, in: folder.raw) }

        var stamp: ProjectFileStamp? { info.flatMap(ProjectFileStamp.init) }
    }

    static let deepest = 512
    /// Where a publish keeps what it takes out of the project until it is
    /// done: `<project>/.rv-rollback-<token>`.
    static let rollbackPrefix = ".rv-rollback-"

    static func openFolder(_ name: String, in folder: Int32) -> OwnedDescriptor? {
        OwnedDescriptor(openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    static func openFile(_ name: String, in folder: Int32) -> OwnedDescriptor? {
        // A pipe someone puts there meanwhile must not hold rv up.
        OwnedDescriptor(openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
    }

    static func info(_ name: String, in folder: Int32) -> stat? {
        var info = stat()
        return fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 ? info : nil
    }

    static func info(_ descriptor: Int32) -> stat? {
        var info = stat()
        return fstat(descriptor, &info) == 0 ? info : nil
    }

    /// `relative` under one of rv's own folders, which nobody else changes;
    /// with `making`, the folders on the way to it are made as needed.
    static func place(_ relative: String, under root: Int32, making: Bool = false) -> Place? {
        var parts = relative.split(separator: "/").map(String.init)
        guard let name = parts.popLast(), var folder = openFolder(".", in: root) else { return nil }
        for part in parts {
            if making, mkdirat(folder.raw, part, 0o700) != 0, errno != EEXIST { return nil }
            guard let next = openFolder(part, in: folder.raw) else { return nil }
            folder = next
        }
        return Place(folder: folder, name: name)
    }

    /// Never onto a name that is taken.
    static func move(_ from: borrowing Place, to: borrowing Place) -> Bool {
        if renameToNewName(from.name, in: from.folder.raw, to: to.name, under: to.folder.raw) == 0 { return true }
        guard errno == EINVAL || errno == ENOTSUP || errno == ENOSYS else { return false }
        // A file system that can't promise that in one step. A second name
        // is refused when it is taken, and a folder can't have one.
        if linkat(from.folder.raw, from.name, to.folder.raw, to.name, 0) == 0 {
            return unlinkat(from.folder.raw, from.name, 0) == 0
        }
        guard errno != EEXIST, to.info == nil, errno == ENOENT else { return false }
        return renameat(from.folder.raw, from.name, to.folder.raw, to.name) == 0
    }

    /// Permission bits only: a shared folder stays set-group-id.
    static func setMode(_ place: borrowing Place, _ mode: UInt32) -> Bool {
        guard let info = place.info else { return false }
        return fchmodat(place.folder.raw, place.name, info.st_mode & 0o7000 | mode, AT_SYMLINK_NOFOLLOW) == 0
    }

    static func linkTarget(_ name: String, in folder: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(folder, name, &buffer, buffer.count)
        guard count > 0, count < buffer.count else { return nil }
        return String(validating: buffer[0..<count].map(UInt8.init(bitPattern:)), as: UTF8.self)
    }

    /// The names of `folder`, sorted into what a copy holds and what it
    /// leaves out. `device` is the project's (or the copy's) own.
    static func list(
        _ folder: Int32, device: UInt64, isRoot: Bool
    ) -> Result<Listing, ProjectTreeError> {
        // Its own place in the folder: a duplicate would share it.
        guard let own = openFolder(".", in: folder) else { return .failure(.failed(".", errno)) }
        let raw: [[UInt8]]
        switch directoryNames(own.raw) {
        case .names(let names): raw = names
        case .failed(let reason): return .failure(.failed(".", reason))
        case .tooMany: return .failure(.failed(".", EOVERFLOW))
        }
        var listing = Listing()
        var readable: [String: Int] = [:]
        for bytes in raw {
            guard let name = String(validating: bytes, as: UTF8.self) else {
                listing.leftOut.append((String(decoding: bytes, as: UTF8.self), .name))
                continue
            }
            readable[name, default: 0] += 1
        }
        if isRoot == false, readable[BoxGuestPlan.gitMarkerName] != nil,
            holdsOtherCheckout(folder)
        {
            return .success(Listing(isOtherCheckout: true))
        }
        for (name, count) in readable {
            // Two names that differ only in how a letter is spelled in bytes
            // are one name to Swift.
            if count > 1 {
                listing.leftOut.append((name, .name))
                continue
            }
            if isRoot, name.hasPrefix(rollbackPrefix) { continue }
            // Gone since it was listed.
            guard let info = info(name, in: folder) else { continue }
            sort(name, info, device: device, hasSibling: { readable[$0] != nil }, into: &listing)
        }
        return .success(listing)
    }

    private static func sort(
        _ name: String, _ info: stat, device: UInt64, hasSibling: (String) -> Bool, into listing: inout Listing
    ) {
        let isFolder = info.st_mode & S_IFMT == S_IFDIR
        if BoxGuestPlan.skipsInCopy(name, isDirectory: { isFolder }, hasSibling: hasSibling) {
            listing.buildFolders.append(name)
        } else if UInt64(info.st_dev) != device {
            listing.leftOut.append((name, .otherFileSystem))
        } else if let stamp = ProjectFileStamp(info) {
            listing.entries.append(Entry(name: name, stamp: stamp))
        } else {
            listing.leftOut.append((name, .special))
        }
    }

    /// Whether `folder` is a linked worktree. One whose `.git` can't be read
    /// is taken for one: nothing in it is then copied, written or removed.
    static func holdsOtherCheckout(_ folder: Int32) -> Bool {
        let name = BoxGuestPlan.gitMarkerName
        guard let info = info(name, in: folder), info.st_mode & S_IFMT == S_IFREG else { return false }
        let limit = BoxGuestPlan.maximumGitMarkerBytes
        guard info.st_size <= limit else { return false }
        guard let marker = openFile(name, in: folder) else { return true }
        var buffer = [UInt8](repeating: 0, count: limit + 1)
        let count = Glibc.read(marker.raw, &buffer, buffer.count)
        guard count >= 0 else { return true }
        return count <= limit && BoxGuestPlan.isLinkedWorktreeMarker(buffer.prefix(count))
    }

    /// Everything in a copy. What a copy never holds is an error of its own:
    /// `leftOut` is empty for a copy only rv wrote in.
    static func read(_ root: Int32) -> Result<(tree: ProjectCopyTree, leftOut: [ProjectLeftOut]), ProjectTreeError> {
        guard let device = info(root).map({ UInt64($0.st_dev) }) else { return .failure(.failed(".", errno)) }
        var reader = Reader(device: device)
        do throws(ProjectTreeError) {
            try reader.read(root, prefix: "", depth: 0)
        } catch {
            return .failure(error)
        }
        return .success((reader.tree, reader.leftOut))
    }

    private struct Reader {
        let device: UInt64
        var tree = ProjectCopyTree()
        var leftOut: [ProjectLeftOut] = []

        mutating func read(_ folder: Int32, prefix: String, depth: Int) throws(ProjectTreeError) {
            guard depth < deepest else { throw .tooDeep(prefix) }
            let listing: Listing
            switch list(folder, device: device, isRoot: prefix.isEmpty) {
            case .success(let read): listing = read
            case .failure(.failed(_, let reason)): throw .failed(prefix, reason)
            case .failure(let error): throw error
            }
            leftOut += listing.leftOut.map { ProjectLeftOut(relative: prefix + $0.name, reason: $0.reason) }
            tree.buildFolders += listing.buildFolders.map { prefix + $0 }
            if listing.isOtherCheckout { tree.otherCheckouts.append(String(prefix.dropLast())) }
            for entry in listing.entries {
                if blockingWorkIsCancelled() { throw .cancelled }
                let relative = prefix + entry.name
                tree.entries[relative] = entry.stamp
                switch entry.stamp.kind {
                case .file:
                    break
                case .link:
                    guard let target = linkTarget(entry.name, in: folder) else { throw .failed(relative, errno) }
                    tree.targets[relative] = target
                case .folder:
                    guard let child = openFolder(entry.name, in: folder) else { throw .failed(relative, errno) }
                    try read(child.raw, prefix: relative + "/", depth: depth + 1)
                }
            }
        }
    }

    /// Removes everything in `folder`, whatever its modes and however many
    /// other names a file has: only names here go. False when something is
    /// left.
    static func removeContents(of folder: Int32, depth: Int = 0) -> Bool {
        guard depth < deepest, let own = openFolder(".", in: folder),
            case .names(let names) = directoryNames(own.raw)
        else { return false }
        var emptied = true
        for bytes in names where remove(bytes.map(CChar.init(bitPattern:)) + [0], in: folder, depth: depth) == false {
            emptied = false
        }
        return emptied
    }

    /// `name` is the bytes the folder gave, with a NUL: it need not be text.
    private static func remove(_ name: [CChar], in folder: Int32, depth: Int) -> Bool {
        if unlinkat(folder, name, 0) == 0 || errno == ENOENT { return true }
        if errno == EACCES {
            // A folder the project keeps read-only.
            guard fchmod(folder, 0o700) == 0 else { return false }
            if unlinkat(folder, name, 0) == 0 { return true }
        }
        guard errno == EISDIR || errno == EPERM else { return false }
        if unlinkat(folder, name, AT_REMOVEDIR) == 0 { return true }
        var child = OwnedDescriptor(openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        if child == nil, errno == EACCES, fchmodat(folder, name, 0o700, AT_SYMLINK_NOFOLLOW) == 0 {
            child = OwnedDescriptor(openat(folder, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        }
        guard let child else { return false }
        return removeContents(of: child.raw, depth: depth + 1) && unlinkat(folder, name, AT_REMOVEDIR) == 0
    }
}

extension ProjectFileStamp {
    /// Nil for what no copy holds: a socket, pipe or device.
    init?(_ info: stat) {
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .folder
        case S_IFLNK: kind = .link
        default: return nil
        }
        device = UInt64(info.st_dev)
        inode = UInt64(info.st_ino)
        links = UInt64(info.st_nlink)
        mode = info.st_mode & 0o777
        size = Int64(info.st_size)
        written = Moment(info.st_mtim)
        changed = Moment(info.st_ctim)
    }
}

extension ProjectFileStamp.Moment {
    init(_ time: timespec) {
        self.init(seconds: Int64(time.tv_sec), nanoseconds: Int64(time.tv_nsec))
    }
}
#endif
