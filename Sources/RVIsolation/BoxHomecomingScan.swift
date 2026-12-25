#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolationCore

/// Reads the saved tree and the box into a `BoxReview`. Read-only: it
/// never follows a link, opens every file with `O_NOFOLLOW`, and only
/// walks into names `lstat` says are folders. Plain directories, so it
/// runs (and is tested) on Linux too.
public enum BoxHomecomingScan {
    public enum Failure: Error, Equatable, Sendable {
        /// A root or a folder in it could not be read.
        case unreadable(String)
        /// More names than a review can hold.
        case tooLarge(Int)
    }

    /// The most names rv reads from the two trees together.
    public static let maxEntries = 400_000

    /// Everything that changed between `savedRoot` (the project as it was
    /// when the box started at `startedAt`) and `boxRoot`. With the
    /// `snapshot` rv took when the box started, names replaced outside the
    /// box since are listed in `replaced`.
    public static func review(
        savedRoot: String, boxRoot: String, startedAt: Date, snapshot: BoxSnapshot? = nil
    ) -> Result<BoxReview, Failure> {
        var review: BoxReview
        switch changes(savedRoot: savedRoot, boxRoot: boxRoot, startedAt: startedAt, snapshot: snapshot) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): review = value
        }
        if let snapshot {
            switch replaced(savedRoot: savedRoot, snapshot: snapshot) {
            case .failure(let failure): return .failure(failure)
            case .success(let names): review.replaced = names
            }
        }
        return .success(review)
    }

    /// The names under `savedRoot` that publish would refuse to write
    /// over: a different file (device, inode or kind) than `snapshot`
    /// recorded, a file whose link count changed, or a new name that is a
    /// hard link to another. Publish rejects the whole close for any one.
    public static func replaced(savedRoot: String, snapshot: BoxSnapshot) -> Result<[String], Failure> {
        let live: [String: BoxInodeStamp]
        switch stamps(savedRoot) {
        case .failure(let failure): return .failure(failure)
        case .success(let value): live = value
        }
        return .success(live.keys.sorted().filter { relative in
            guard let now = live[relative] else { return false }
            guard let then = snapshot.stamps[relative] else {
                return now.kind != .directory && now.links > 1
            }
            return now.isStill(then) == false
        })
    }

    private static func changes(
        savedRoot: String, boxRoot: String, startedAt: Date, snapshot: BoxSnapshot?
    ) -> Result<BoxReview, Failure> {
        let saved: [String: BoxTreeEntry]
        let box: [String: BoxTreeEntry]
        var savedSkipped = Set<String>()
        var boxSkipped: [String] = []
        var checkouts: [String] = []
        switch walk(savedRoot, budget: maxEntries, skipAtRoot: { _ in false }, skipped: { savedSkipped.insert($0) }) {
        case .failure(let failure): return .failure(failure)
        case .success(let entries): saved = entries
        }
        // The volume's own bookkeeping folders (`.fseventsd`, `.Trashes`)
        // are not project content unless the project had them too.
        switch walk(boxRoot, budget: maxEntries - saved.count, skipAtRoot: { name in
            WorkspaceFilesystemMetadata.isBookkeepingName(name) && saved[name] == nil
        }, skipped: { boxSkipped.append($0) }, checkout: { checkouts.append($0) }) {
        case .failure(let failure): return .failure(failure)
        case .success(let entries): box = entries
        }
        var links: [String: String] = [:]
        for (relative, entry) in box {
            if case .symlink(let target) = entry.kind { links[relative] = target }
        }
        let table = WorkspaceLinkTable(links)
        let names = Set(saved.keys).union(box.keys)
        var changes: [BoxPathChange] = []
        for relative in names.sorted() {
            let before = saved[relative]
            let after = box[relative]
            let (same, lines) = compare(
                relative, saved: before, box: after,
                savedRoot: savedRoot, boxRoot: boxRoot, startedAt: startedAt)
            if let change = BoxHomecoming.classify(
                relative, saved: before, box: after, sameContent: same, lines: lines, startedAt: startedAt,
                existedAtStart: snapshot.map { $0.stamps[relative] != nil },
                linkStaysInside: { workspaceSymlinkTargetStaysInside(link: $0, target: $1, links: table) })
            {
                changes.append(change)
            }
        }
        var review = BoxHomecoming.review(changes, names: names, startedAt: startedAt)
        // Build output the box made (no copy holds it): it never comes
        // home, and the review says so.
        review.buildOutput = boxSkipped.filter { savedSkipped.contains($0) == false }.sorted()
        // The box copy holds your other checkouts as empty folders: one with
        // its marker was made in the box.
        review.checkouts = checkouts.sorted()
        return .success(review)
    }

    /// Whether the two sides hold the same content, and the line counts
    /// when they differ and both are text.
    static func compare(
        _ relative: String, saved: BoxTreeEntry?, box: BoxTreeEntry?,
        savedRoot: String, boxRoot: String, startedAt: Date
    ) -> (Bool, BoxLineCount?) {
        let savedPath = savedRoot + "/" + relative
        let boxPath = boxRoot + "/" + relative
        switch (saved?.kind, box?.kind) {
        case (.symlink(let left)?, .symlink(let right)?):
            return (left == right, nil)
        case (.file?, .file?):
            guard let saved, let box else { return (false, nil) }
            if saved.size == box.size {
                // Neither side was touched since the box started: the copy
                // rv made then is still the saved file.
                if saved.changedAt <= startedAt, BoxHomecoming.changedInBox(box, startedAt: startedAt) == false {
                    return (true, nil)
                }
                if BoxFileRead.sameBytes(savedPath, boxPath) == true { return (true, nil) }
            }
            // Only the box copy's masked keys differ (plan 5.3): unchanged.
            if BoxCopySecretMask.differsOnlyByMask(relative, savedPath: savedPath, boxPath: boxPath) {
                return (true, nil)
            }
            return (false, counted(old: saved.size, savedPath, new: box.size, boxPath))
        case (.file?, nil):
            return (false, counted(old: saved?.size ?? 0, savedPath, new: nil, nil))
        case (nil, .file?):
            return (false, counted(old: nil, nil, new: box?.size ?? 0, boxPath))
        default:
            return (false, nil)
        }
    }

    /// The lines two versions of a file differ by. Nil where one is large,
    /// can't be read or is not text.
    static func counted(old: UInt64?, _ oldPath: String?, new: UInt64?, _ newPath: String?) -> BoxLineCount? {
        let limit = UInt64(BoxLineDiff.maxBytes)
        guard (old ?? 0) <= limit, (new ?? 0) <= limit else { return nil }
        var before: Data?
        var after: Data?
        if let oldPath {
            guard let data = BoxFileRead.contents(oldPath, limit: BoxLineDiff.maxBytes) else { return nil }
            before = data
        }
        if let newPath {
            guard let data = BoxFileRead.contents(newPath, limit: BoxLineDiff.maxBytes) else { return nil }
            after = data
        }
        return BoxLineDiff.count(old: before, new: after)
    }

    /// Every name under `root`, keyed by its path relative to `root`;
    /// the folders no box copy holds are left out at any depth, each one
    /// told to `skipped` (its relative path). Another checkout below the
    /// root reads as an empty folder and is told to `checkout`.
    static func walk(
        _ root: String, budget: Int, skipAtRoot: (String) -> Bool, skipped: (String) -> Void = { _ in },
        checkout: (String) -> Void = { _ in }
    ) -> Result<[String: BoxTreeEntry], Failure> {
        guard let top = entry(at: root), top.isDirectory else { return .failure(.unreadable(root)) }
        var entries: [String: BoxTreeEntry] = [:]
        var pending = [""]
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                return .failure(.unreadable(directory))
            }
            let listed = Set(names)
            if relative.isEmpty == false, isLinkedWorktree(directory, listed: listed) {
                checkout(relative)
                continue
            }
            for name in names.sorted() {
                if relative.isEmpty, skipAtRoot(name) { continue }
                let child = relative.isEmpty ? name : relative + "/" + name
                // No box copy holds these (BoxGuestPlan.copySkippedFolders),
                // so the review neither lists nor touches them on either side.
                if BoxGuestPlan.skipsInCopy(
                    name, isDirectory: { isRealDirectory(root + "/" + child) }, hasSibling: listed.contains)
                {
                    skipped(child)
                    continue
                }
                guard let found = entry(at: root + "/" + child) else {
                    return .failure(.unreadable(root + "/" + child))
                }
                entries[child] = found
                guard entries.count <= budget else { return .failure(.tooLarge(maxEntries)) }
                if found.isDirectory { pending.append(child) }
            }
        }
        return .success(entries)
    }

    /// Every name under `root` with its kind, size, mode and change time
    /// (the later of mtime and ctime). Two equal states mean nothing under
    /// `root` was written, renamed or chmodded in between.
    public static func state(_ root: String) -> Result<BoxTreeState, Failure> {
        walk(root, budget: maxEntries, skipAtRoot: { _ in false }).map(BoxTreeState.init)
    }

    /// The device, inode and link count of every name under `root` but
    /// the folders no box copy holds (the snapshot leaves them out too).
    static func stamps(_ root: String) -> Result<[String: BoxInodeStamp], Failure> {
        var stamps: [String: BoxInodeStamp] = [:]
        var pending = [""]
        while let relative = pending.popLast() {
            let directory = relative.isEmpty ? root : root + "/" + relative
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory) else {
                return .failure(.unreadable(directory))
            }
            let listed = Set(names)
            // Another checkout inside the project reads as an empty folder.
            if relative.isEmpty == false, isLinkedWorktree(directory, listed: listed) { continue }
            for name in names {
                let child = relative.isEmpty ? name : relative + "/" + name
                if BoxGuestPlan.skipsInCopy(
                    name, isDirectory: { isRealDirectory(root + "/" + child) }, hasSibling: listed.contains)
                {
                    continue
                }
                var info = stat()
                guard (root + "/" + child).contains("\0") == false, lstat(root + "/" + child, &info) == 0 else {
                    return .failure(.unreadable(root + "/" + child))
                }
                let stamp = BoxInodeStamp(info)
                stamps[child] = stamp
                guard stamps.count <= maxEntries else { return .failure(.tooLarge(maxEntries)) }
                if stamp.kind == .directory { pending.append(child) }
            }
        }
        return .success(stamps)
    }

    /// Whether `directory`, a folder below a walk's root, is another
    /// checkout (``BoxGuestPlan/isLinkedWorktreeMarker(_:)``): no box copy
    /// holds what is inside it, so every walk reads it as empty.
    static func isLinkedWorktree(_ directory: String, listed: Set<String>) -> Bool {
        guard listed.contains(BoxGuestPlan.gitMarkerName),
            let marker = BoxFileRead.contents(
                directory + "/" + BoxGuestPlan.gitMarkerName, limit: BoxGuestPlan.maximumGitMarkerBytes)
        else { return false }
        return BoxGuestPlan.isLinkedWorktreeMarker(marker)
    }

    /// Whether `path` is a folder itself, not a link to one.
    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return path.contains("\0") == false && lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    /// `lstat(2)`, as a tree entry; nil when it can't be read.
    static func entry(at path: String) -> BoxTreeEntry? {
        guard path.contains("\0") == false else { return nil }
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        let changed = TimeInterval(info.st_ctimespec.tv_sec) + TimeInterval(info.st_ctimespec.tv_nsec) / 1e9
        #else
        let modified = TimeInterval(info.st_mtim.tv_sec) + TimeInterval(info.st_mtim.tv_nsec) / 1e9
        let changed = TimeInterval(info.st_ctim.tv_sec) + TimeInterval(info.st_ctim.tv_nsec) / 1e9
        #endif
        let kind: BoxTreeEntry.Kind
        switch info.st_mode & S_IFMT {
        case S_IFREG: kind = .file
        case S_IFDIR: kind = .directory
        case S_IFLNK:
            guard let target = BoxFileRead.linkTarget(path) else { return nil }
            kind = .symlink(target: target)
        default: kind = .special
        }
        return BoxTreeEntry(
            kind: kind, size: UInt64(max(0, info.st_size)), mode: UInt16(info.st_mode & 0o7777),
            changedAt: Date(timeIntervalSince1970: max(modified, changed)))
    }
}

/// Bounded reads that never follow a link at the last name.
enum BoxFileRead {
    /// The file's bytes, or nil when it is not a regular file or holds
    /// more than `limit`.
    static func contents(_ path: String, limit: Int) -> Data? {
        guard let descriptor = openRegular(path) else { return nil }
        return contents(descriptor: descriptor.raw, limit: limit)
    }

    /// The rest of an open file's bytes, or nil past `limit`.
    static func contents(descriptor: Int32, limit: Int) -> Data? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer[0..<count])
            if data.count > limit { return nil }
        }
    }

    /// Whether two regular files hold the same bytes; nil when either
    /// can't be read.
    static func sameBytes(_ left: String, _ right: String) -> Bool? {
        guard let first = openRegular(left) else { return nil }
        guard let second = openRegular(right) else { return nil }
        var a = [UInt8](repeating: 0, count: 65_536)
        var b = [UInt8](repeating: 0, count: 65_536)
        while true {
            guard let countA = fill(first.raw, &a), let countB = fill(second.raw, &b) else { return nil }
            if countA != countB || a[0..<countA] != b[0..<countB] { return false }
            if countA == 0 { return true }
        }
    }

    /// The link's target text; nil when it is not a link.
    static func linkTarget(_ path: String) -> String? {
        linkTarget(path, in: AT_FDCWD)
    }

    /// The target of the link `name` in the folder `folder`.
    static func linkTarget(_ name: String, in folder: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = buffer.withUnsafeMutableBufferPointer { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return readlinkat(folder, name, base, raw.count - 1)
        }
        guard count >= 0 else { return nil }
        return String(decoding: buffer[0..<count].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// Without waiting: opening a named pipe an agent left under a file's
    /// name would block until someone writes to it.
    static func openRegular(_ path: String) -> OwnedDescriptor? {
        guard path.contains("\0") == false,
            let descriptor = OwnedDescriptor(open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        else { return nil }
        var info = stat()
        guard fstat(descriptor.raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return descriptor
    }

    /// Reads until `buffer` is full or the file ends; nil on an error.
    private static func fill(_ descriptor: Int32, _ buffer: inout [UInt8]) -> Int? {
        var total = 0
        while total < buffer.count {
            let count = buffer.withUnsafeMutableBytes { raw in
                read(descriptor, raw.baseAddress.map { $0 + total }, raw.count - total)
            }
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            total += count
        }
        return total
    }
}

/// One name's identity: which file it is, not what it holds.
public struct BoxInodeStamp: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case directory
        case regular
        case symlink
        case other
    }

    public var device: UInt64
    public var inode: UInt64
    public var links: UInt64
    public var kind: Kind

    public init(device: UInt64, inode: UInt64, links: UInt64, kind: Kind) {
        self.device = device
        self.inode = inode
        self.links = links
        self.kind = kind
    }

    init(_ info: stat) {
        let kind: Kind
        switch info.st_mode & S_IFMT {
        case S_IFDIR: kind = .directory
        case S_IFREG: kind = .regular
        case S_IFLNK: kind = .symlink
        default: kind = .other
        }
        self.init(device: UInt64(info.st_dev), inode: UInt64(info.st_ino), links: UInt64(info.st_nlink), kind: kind)
    }

    /// Publish's rule (`workspaceInodeAcceptableForPublish`): the same
    /// file, and for a file or link, no new names for it. A folder's link
    /// count moves with what is inside it.
    func isStill(_ recorded: BoxInodeStamp) -> Bool {
        guard device == recorded.device, inode == recorded.inode, kind == recorded.kind else { return false }
        return kind == .directory || links == recorded.links
    }
}

/// Every name's identity when the box started, as the workspace host
/// recorded it beside the lifecycle log.
public struct BoxSnapshot: Equatable, Sendable {
    public var stamps: [String: BoxInodeStamp]

    public init(stamps: [String: BoxInodeStamp]) {
        self.stamps = stamps
    }

    /// The host's snapshot file (`WorkspaceRecovery.writeSnapshot`), read
    /// only when it is the regular file recorded as `device`/`inode`.
    public static func read(path: String, device: UInt64, inode: UInt64) -> BoxSnapshot? {
        guard let descriptor = BoxFileRead.openRegular(path) else { return nil }
        var info = stat()
        guard fstat(descriptor.raw, &info) == 0, UInt64(info.st_dev) == device, UInt64(info.st_ino) == inode,
            let data = BoxFileRead.contents(descriptor: descriptor.raw, limit: 512 * 1024 * 1024),
            let file = try? JSONDecoder().decode(File.self, from: data)
        else { return nil }
        var stamps: [String: BoxInodeStamp] = [:]
        for entry in file.entries {
            guard let kind = BoxInodeStamp.Kind(rawValue: entry.kind), kind != .other, stamps[entry.path] == nil
            else { return nil }
            stamps[entry.path] = BoxInodeStamp(device: entry.device, inode: entry.inode, links: entry.linkCount, kind: kind)
        }
        return BoxSnapshot(stamps: stamps)
    }

    private struct File: Decodable {
        struct Entry: Decodable {
            var path: String
            var device: UInt64
            var inode: UInt64
            var linkCount: UInt64
            var kind: String
        }

        var entries: [Entry]
    }
}

/// A tree as `BoxHomecomingScan.state` read it, to compare with a later read.
public struct BoxTreeState: Equatable, Sendable {
    var entries: [String: BoxTreeEntry]

    /// The names whose entry differs between the two reads, sorted.
    public func changed(since earlier: BoxTreeState) -> [String] {
        Set(entries.keys).union(earlier.entries.keys)
            .filter { entries[$0] != earlier.entries[$0] }
            .sorted()
    }
}
