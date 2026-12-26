#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// One kept copy, as `rv undo` lists it. Written last, so a copy without
/// a manifest never existed.
public struct UndoManifest: Sendable, Equatable, Codable {
    public static let schema = 1

    public enum Kind: String, Sendable, Equatable, Codable {
        /// Git commits: `head`, and `stash` with the unsaved changes, whose
        /// new objects are in the copy's `objects/` (never the repository).
        case git
        /// File copies under `data/`, repo-relative.
        case files
        /// Copies of files outside the repository a write replaced:
        /// `data/<n>/<name>` holds the old `paths[n]`, which is absolute.
        case outside
        /// Nothing was kept; `notes` say why.
        case skipped
    }

    public struct Git: Sendable, Equatable, Codable {
        public var head: String
        public var stash: String?
    }

    public var schema: Int
    public var id: String
    /// The hook call it was kept for: one command's copies go back together
    /// (`UndoMoment`). Nil in copies made before it was kept.
    public var call: String? = nil
    public var createdAt: Date
    public var host: String
    public var command: String
    public var reason: UndoReason
    public var repoRoot: String
    public var kind: Kind
    public var git: Git?
    /// Repo-relative paths copied under `data/` (top level of each copy);
    /// for `outside`, the absolute paths the copies came from.
    public var paths: [String]
    public var tally: UndoTally
    public var notes: [String]
    /// For `outside`: where the agent worked when the write ran, its
    /// repository root or else its folder. `rv undo` offers the copy
    /// there, not everywhere. Nil in copies made before it was kept.
    public var scope: String? = nil
    /// True for a copy kept before a command rv could not read
    /// (`UndoRequest.unread`). Nil in every other copy.
    public var unread: Bool? = nil
    /// What the copy holds, in one word, so an identical earlier one is
    /// dropped (`UndoStore.removeSame`). Nil in copies that are never.
    public var content: String? = nil
    /// Of a file copy: the files the command wrote over, and folders where
    /// it could write over any, each in `paths` or below one of them.
    /// `rv undo` puts these back in their place and renames what is there;
    /// everything else it only puts back where it is missing.
    public var replaced: [String]? = nil
}

extension UndoManifest {
    /// Whether `rv undo` run in `cwd` (inside the project `repository`, if
    /// any) offers this copy: a project's copies there, and a copy of files
    /// outside any project where the agent worked when it was made (or below
    /// that folder, outside a project). An older outside copy that recorded
    /// no scope is offered only outside a project.
    public func isOffered(repository: String?, cwd: String) -> Bool {
        guard let scope = repoRoot.isEmpty ? scope : repoRoot else { return repository == nil }
        let here = UndoKeeper.realPath(repository ?? cwd) ?? (repository ?? cwd)
        if here == scope { return true }
        return repository == nil && here.hasPrefix(scope.hasSuffix("/") ? scope : scope + "/")
    }
}

/// The owner-only store of kept copies: `<root>/<id>/manifest.json`, and
/// `<root>/<id>/data/` (file copies) or `<root>/<id>/objects/` (the git
/// objects a git copy made). The root and every copy are 0700, the manifest
/// 0600. rvd writes; `rv undo` reads and restores.
public struct UndoStore: Sendable {
    public let root: URL
    /// Leave an earlier copy of the same work where it is: whether the
    /// command of the new one runs is not decided yet.
    var keepsSame = false

    public init(root: URL) {
        self.root = root
    }

    /// `~/.config/rv/undo` for a config directory.
    public static func inConfigDirectory(_ configDirectory: URL) -> UndoStore {
        UndoStore(root: configDirectory.appendingPathComponent("undo", isDirectory: true))
    }

    static let manifestName = "manifest.json"
    /// Room for `UndoLimits.maxEntries` paths.
    static let maxManifestBytes = 8 * 1024 * 1024
    static let dataName = "data"
    static let objectsName = "objects"

    /// `20261127-140312-1a2b`: sorts by time.
    static func makeID(now: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let random = String(UInt16.random(in: .min ... .max), radix: 16)
        return formatter.string(from: now) + "-" + String(repeating: "0", count: 4 - random.count) + random
    }

    /// An id is ours only in our own shape: never a path.
    static func isID(_ text: String) -> Bool {
        text.count == 20 && text.allSatisfy { $0.isNumber || $0 == "-" || ("a"..."f").contains($0) }
    }

    /// Makes the root (0700) and a fresh copy directory in it.
    func makeCopy(id: String) throws(UndoSkip) -> UndoFD {
        let path = root.path
        if mkdir(path, 0o700) != 0, errno != EEXIST { throw .io(path, errno: errno) }
        let rootFD = try UndoTree.openDirectory(path)
        var info = stat()
        // The root must be ours and closed to everyone else.
        guard fstat(rootFD.raw, &info) == 0, info.st_uid == getuid() else { throw .io(path, errno: EPERM) }
        if info.st_mode & 0o077 != 0 { _ = fchmod(rootFD.raw, 0o700) }
        guard mkdirat(rootFD.raw, id, 0o700) == 0 else { throw .io(path + "/" + id, errno: errno) }
        let fd = openat(rootFD.raw, id, UndoTree.directoryFlags)
        guard fd >= 0 else { throw .io(path + "/" + id, errno: errno) }
        return UndoFD(fd)
    }

    /// Writes the manifest last, owner-only, through the copy's descriptor.
    /// It waits for the disk, but not for a command rv allows, which may
    /// come many times a minute: a power cut then costs that copy.
    func writeManifest(_ manifest: UndoManifest, in copy: borrowing UndoFD) throws(UndoSkip) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(manifest) else { throw .io(Self.manifestName, errno: EINVAL) }
        let temp = Self.manifestName + ".tmp"
        let fd = openat(copy.raw, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw .io(temp, errno: errno) }
        let file = UndoFD(fd)
        let raw = file.raw
        let written = data.withUnsafeBytes { write(raw, $0.baseAddress, $0.count) }
        guard written == data.count, manifest.reason == .allowed || fsync(file.raw) == 0
        else { throw .io(temp, errno: errno) }
        guard renameat(copy.raw, temp, copy.raw, Self.manifestName) == 0 else { throw .io(temp, errno: errno) }
    }

    /// Every readable manifest, newest first.
    public func list() -> [UndoManifest] { manifests(ids()) }

    /// The newest `count`, by the time in their ids.
    func newest(_ count: Int) -> [UndoManifest] { manifests(ids().suffix(count)) }

    /// The copies' ids, oldest first.
    private func ids() -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root.path) else { return [] }
        return names.filter(Self.isID).sorted()
    }

    private func manifests(_ ids: some Sequence<String>) -> [UndoManifest] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let found: [(manifest: UndoManifest, written: Double)] = ids.compactMap { id in
            let url = root.appendingPathComponent(id).appendingPathComponent(Self.manifestName)
            var written = stat()
            guard let data = try? Self.readOwnerOnly(url.path), lstat(url.path, &written) == 0,
                let manifest = try? decoder.decode(UndoManifest.self, from: data),
                manifest.schema == UndoManifest.schema, manifest.id == id
            else { return nil }
            let time = UndoStat.mtime(written)
            return (manifest, Double(time.seconds) + Double(time.nanoseconds) / 1e9)
        }
        // `createdAt` is kept to the second: of two commands in one, the
        // copy whose manifest was written last is the newer.
        return found.sorted {
            ($0.manifest.createdAt, $0.written) > ($1.manifest.createdAt, $1.written)
        }.map(\.manifest)
    }

    /// Reads a small regular file that is ours and not a link.
    static func readOwnerOnly(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw UndoSkip.io(path, errno: errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
            info.st_size <= maxManifestBytes
        else { throw UndoSkip.io(path, errno: EPERM) }
        return handle.readDataToEndOfFile()
    }

    /// Where a copy's files are.
    public func dataDirectory(of manifest: UndoManifest) -> URL {
        root.appendingPathComponent(manifest.id).appendingPathComponent(Self.dataName, isDirectory: true)
    }

    /// Where a git copy's objects are.
    public func objectsDirectory(of id: String) -> URL {
        root.appendingPathComponent(id).appendingPathComponent(Self.objectsName, isDirectory: true)
    }

    /// Removes one copy's directory (links inside are removed, never
    /// followed), stopping at `deadline` (a later prune finishes it).
    func remove(id: String, deadline: ContinuousClock.Instant? = nil) {
        guard Self.isID(id), let rootFD = try? UndoTree.openDirectory(root.path) else { return }
        let copyFD = openat(rootFD.raw, id, UndoTree.directoryFlags)
        if copyFD >= 0 {
            _ = unlinkat(copyFD, Self.manifestName, 0)
            close(copyFD)
        }
        UndoRemove.tree(id, in: rootFD.raw, deadline: deadline)
    }

    /// Skipped requests keep only their note; at most this many are kept.
    static let maxSkipped = 10

    /// Removes the copies that hold what `manifest`, a newer one, holds: a
    /// hundred programs over the same unsaved work are one copy. Only
    /// copies on its own shelf, so never one kept before a stop that ran in
    /// favour of one that goes sooner. Of an unread run all are looked at,
    /// of any other the last few: the hook waits for this.
    func removeSame(as manifest: UndoManifest, deadline: ContinuousClock.Instant?) {
        guard manifest.content != nil, keepsSame == false else { return }
        let others = manifest.shelf == .unread ? list() : newest(Self.lastFew)
        for other in others where other.id != manifest.id && other.shelf == manifest.shelf && other.kind == manifest.kind
            && other.repoRoot == manifest.repoRoot && other.scope == manifest.scope && other.content == manifest.content
        {
            remove(id: other.id, deadline: deadline)
        }
    }

    static let lastFew = 4

    /// Every copy kept for the same command as one of `manifests`: one
    /// request may make several.
    func together(with manifests: [UndoManifest]) -> [UndoManifest] {
        let ids = Set(manifests.map(\.id)), calls = Set(manifests.compactMap(\.call))
        guard ids.isEmpty == false else { return [] }
        return newest(ids.count * Self.lastFew).filter { ids.contains($0.id) || $0.call.map(calls.contains) == true }
    }

    /// A copy this young, kept before a command nobody stopped, is never
    /// evicted: its command may not have run yet.
    static let runningGrace: TimeInterval = 60

    /// Which copies go, oldest first: expired ones, skipped notes past
    /// `maxSkipped`, then the oldest copies, of any kind, while the store
    /// holds more than `maxCopies` or `maxBytes` (git copies count the
    /// bytes they put in their repository). Each shelf is counted apart
    /// (`UndoManifest.Shelf`), so none pushes out another. Pure.
    static func evictions(
        _ manifests: [UndoManifest], now: Date, retention: TimeInterval = UndoLimits.retention,
        maxCopies: Int = UndoLimits.storeMaxCopies, maxBytes: UInt64 = UndoLimits.storeMaxBytes
    ) -> [UndoManifest] {
        func going(_ shelf: UndoManifest.Shelf, _ maxCopies: Int, _ maxBytes: UInt64) -> [UndoManifest] {
            let own = manifests.filter { $0.shelf == shelf }.sorted { $0.createdAt > $1.createdAt }
            // The hook prunes this shelf only once it is over: a quarter
            // goes at a time, or every command after that would prune.
            let staying = shelf == .allowed && own.count > maxCopies ? maxCopies * 3 / 4 : maxCopies
            let going = evicted(own, now: now, retention: retention, maxCopies: staying, maxBytes: maxBytes)
            return shelf == .stops ? going : going.filter { now.timeIntervalSince($0.createdAt) >= runningGrace }
        }
        return going(.stops, maxCopies, maxBytes)
            + going(.unread, UndoLimits.unreadMaxCopies, UndoLimits.unreadMaxBytes)
            + going(.allowed, UndoLimits.allowedMaxCopies, UndoLimits.allowedMaxBytes)
    }

    private static func evicted(
        _ newestFirst: [UndoManifest], now: Date, retention: TimeInterval, maxCopies: Int, maxBytes: UInt64
    ) -> [UndoManifest] {
        var going = Set<String>()
        for manifest in newestFirst where now.timeIntervalSince(manifest.createdAt) > retention {
            going.insert(manifest.id)
        }
        for manifest in newestFirst.filter({ $0.kind == .skipped && going.contains($0.id) == false })
            .dropFirst(maxSkipped) {
            going.insert(manifest.id)
        }
        let between = betweenTwo(newestFirst)
        let left = newestFirst.filter { going.contains($0.id) == false }
        var staying = left.filter { between.contains($0.id) == false } + left.filter { between.contains($0.id) }
        var bytes = staying.reduce(UInt64(0)) { $0 + $1.storedBytes }
        // Too many: the last goes, whatever its kind. Too big: the last
        // that holds bytes goes (an empty one would not help).
        while staying.count > maxCopies, let last = staying.popLast() {
            going.insert(last.id)
            bytes -= last.storedBytes
        }
        while bytes > maxBytes, let index = staying.lastIndex(where: { $0.storedBytes > 0 }) {
            let last = staying.remove(at: index)
            going.insert(last.id)
            bytes -= last.storedBytes
        }
        return newestFirst.reversed().filter { going.contains($0.id) }
    }

    /// Copies of files kept again and again (a log, a file edited all day)
    /// that are neither the first nor the last of them: those two say what
    /// the files were before the agent began and before its last command.
    private static func betweenTwo(_ newestFirst: [UndoManifest]) -> Set<String> {
        var again: [[String]: [String]] = [:]
        for manifest in newestFirst where manifest.shelf == .allowed && manifest.kind != .skipped {
            again[[manifest.repoRoot] + manifest.paths, default: []].append(manifest.id)
        }
        return Set(again.values.flatMap { $0.dropFirst().dropLast() })
    }

    /// Whether the hook should prune after keeping `manifest`. Not after a
    /// small copy before a command rv allows: reading every manifest each
    /// time would cost more than the copy did. Then only once the store
    /// holds more than all shelves may, or a copy past its time.
    func needsPruning(after manifest: UndoManifest, now: Date) -> Bool {
        if manifest.notes == [UndoOutside.nothingReplacedNote] { return false }
        guard manifest.shelf == .allowed, manifest.tally.bytes < Self.smallCopy else { return true }
        let ids = ids()
        let room = UndoLimits.storeMaxCopies + UndoLimits.unreadMaxCopies + UndoLimits.allowedMaxCopies
        guard ids.count <= room, let oldest = ids.first else { return ids.isEmpty == false }
        return oldest < Self.makeID(now: now.addingTimeInterval(-UndoLimits.retention))
    }

    static let smallCopy: UInt64 = 1024 * 1024

    /// Removes what `evictions` names, oldest first, and leftovers: copies
    /// a crash left without a manifest once they are an hour old, and the
    /// half-removed `data` or `stage` folders a copy cut short left behind.
    /// Each copy loses its manifest first, so a removal cut short by
    /// `deadline` leaves a leftover a later prune finishes, never a half
    /// copy `rv undo` lists. Returns the copies whose manifests went.
    @discardableResult
    public func prune(
        now: Date, deadline: ContinuousClock.Instant? = nil, retention: TimeInterval = UndoLimits.retention,
        maxCopies: Int = UndoLimits.storeMaxCopies, maxBytes: UInt64 = UndoLimits.storeMaxBytes
    ) -> [UndoManifest] {
        guard let rootFD = try? UndoTree.openDirectory(root.path) else { return [] }
        let kept = list()
        var removed: [UndoManifest] = []
        for manifest in Self.evictions(kept, now: now, retention: retention, maxCopies: maxCopies, maxBytes: maxBytes) {
            if let deadline, ContinuousClock.now >= deadline { return removed }
            let copyFD = openat(rootFD.raw, manifest.id, UndoTree.directoryFlags)
            if copyFD >= 0 {
                _ = unlinkat(copyFD, Self.manifestName, 0)
                close(copyFD)
            }
            removed.append(manifest)
            UndoRemove.tree(manifest.id, in: rootFD.raw, deadline: deadline)
        }
        let removedIDs = Set(removed.map(\.id))
        for manifest in kept where removedIDs.contains(manifest.id) == false {
            if let deadline, ContinuousClock.now >= deadline { return removed }
            let copyFD = openat(rootFD.raw, manifest.id, UndoTree.directoryFlags)
            guard copyFD >= 0 else { continue }
            let copy = UndoFD(copyFD)
            UndoRemove.tree(UndoGitCopy.stageName, in: copy.raw, deadline: deadline)
            if manifest.kind != .files, manifest.kind != .outside { UndoRemove.tree(Self.dataName, in: copy.raw, deadline: deadline) }
            if manifest.kind != .git { UndoRemove.tree(Self.objectsName, in: copy.raw, deadline: deadline) }
        }
        let listed = Set(kept.map(\.id)).subtracting(removedIDs)
        let budget = UndoBudget(maxEntries: .max, deadline: deadline ?? .now + .seconds(86_400))
        let names = (try? UndoTree.names(in: rootFD, shown: root.path, budget: budget)) ?? []
        for id in names where Self.isID(id) && listed.contains(id) == false {
            if let deadline, ContinuousClock.now >= deadline { break }
            var info = stat()
            guard fstatat(rootFD.raw, id, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
            let leftover = removedIDs.contains(id)
            guard leftover || now.timeIntervalSince1970 - Double(UndoStat.mtime(info).seconds) > 3600 else { continue }
            UndoRemove.tree(id, in: rootFD.raw, deadline: deadline)
        }
        return removed
    }
}

extension UndoManifest {
    /// Copies counted apart in the store, so that a kind made all day never
    /// pushes out one made before a stop.
    enum Shelf {
        /// Kept before a command rv would have stopped.
        case stops
        /// Kept before a command rv could not read (`unread`).
        case unread
        /// Kept before a command rv allows.
        case allowed
    }

    var shelf: Shelf {
        if unread == true { return .unread }
        return reason == .allowed ? .allowed : .stops
    }

    /// Bytes this copy holds in the store (for a git copy, the bytes it
    /// handed git, an upper bound on its compressed objects). Capped: any
    /// process running as the person can write the number, and rvd adds
    /// them up.
    var storedBytes: UInt64 { kind == .skipped ? 0 : min(tally.bytes, UndoLimits.storeMaxBytes * 2) }
}

/// Text from a manifest, which any process running as the person can
/// write, made safe for a terminal: control characters (C0, DEL, C1),
/// format characters (bidi overrides and isolates, zero-width marks) and
/// line or paragraph separators are dropped.
public enum UndoText {
    public static func plain(_ text: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                continue
            default:
                scalars.append(scalar)
            }
        }
        return String(scalars)
    }
}
