#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVFileStore
import RVIsolationCore

/// Runs a `BoxHomePlan` on the box before it closes. Every copy into the
/// trash runs first; the first step that fails stops the rest, so a
/// change is never undone in the box unless its box version is already
/// kept.
///
/// Every write goes through a folder descriptor: each folder on the way is
/// opened `O_DIRECTORY | O_NOFOLLOW` from the one before it (made with
/// `mkdirat` when a restore needs it), so no write passes through a link.
/// A name is replaced by writing a new file beside it (`O_EXCL |
/// O_NOFOLLOW`) and renaming it over the old one: when a write fails, the
/// old version is still there.
public enum BoxHomecomingApply {
    public enum Outcome: Equatable, Sendable {
        /// Every step ran. `trash` is the entry holding the dropped work,
        /// when anything was dropped.
        case applied(trash: BoxTrashEntry?)
        /// The step on `path` failed; the steps before it ran. Dropped work
        /// already copied is in `trash`.
        case failed(path: String, trash: BoxTrashEntry?)
    }

    /// The name a replacement is written under before it is renamed into
    /// place. One left behind (the run was stopped mid-copy) is listed in
    /// the next review and dropped.
    public static let unfinishedPrefix = ".rv-home-"

    static func isUnfinishedCopy(_ relative: String) -> Bool {
        let name = BoxPath.name(relative)
        return name.hasPrefix(unfinishedPrefix)
            && UUID(uuidString: String(name.dropFirst(unfinishedPrefix.count))) != nil
    }

    public static func apply(
        _ plan: BoxHomePlan, savedRoot: String, boxRoot: String, project: String,
        trash: BoxTrash, now: Date
    ) -> Outcome {
        var entry: BoxTrashEntry?
        // Folders a restore made or put back. Each takes its saved mode
        // only once everything is in place, so a read-only folder (0555)
        // never refuses its own files.
        let folders = BoxFolder.Made()
        for step in plan.steps {
            let ok: Bool
            switch step {
            case .trash(let relative):
                if entry == nil {
                    guard case .success(let made) = trash.makeEntry(from: project, now: now) else {
                        return .failed(path: relative, trash: nil)
                    }
                    entry = made
                }
                guard let entry else { return .failed(path: relative, trash: nil) }
                let copies = entry.path + "/" + BoxTrash.copiesFolder
                ok = copy(relative, from: boxRoot, to: copies, as: relative, folders: .private, replacing: false)
            case .placeBeside(let relative, let name):
                ok = copy(relative, from: boxRoot, to: boxRoot, as: name, folders: .existing, replacing: false)
            case .restore(let relative):
                ok = restore(relative, savedRoot: savedRoot, boxRoot: boxRoot, folders: folders)
            case .remove(let relative):
                ok = removeName(relative, boxRoot: boxRoot)
            case .removeFolder(let relative):
                ok = removeFolder(relative, boxRoot: boxRoot)
            }
            guard ok else { return .failed(path: step.relative, trash: entry) }
        }
        let depth: (String) -> Int = { $0.split(separator: "/").count }
        for relative in folders.paths.sorted(by: { depth($0) > depth($1) || (depth($0) == depth($1) && $0 < $1) }) {
            guard let saved = BoxHomecomingScan.entry(at: savedRoot + "/" + relative), saved.isDirectory,
                BoxFolder.with(relative, in: boxRoot, making: .existing, { fchmod($0, mode_t(saved.mode)) == 0 })
            else { return .failed(path: relative, trash: entry) }
        }
        return .applied(trash: entry)
    }

    /// The saved version of `relative` in place of the box's: a file or
    /// link renamed over the box's, or a folder made (when missing) and
    /// given its saved mode. Missing folders on the way are made with
    /// their saved modes.
    static func restore(_ relative: String, savedRoot: String, boxRoot: String, folders: BoxFolder.Made) -> Bool {
        guard let saved = BoxHomecomingScan.entry(at: savedRoot + "/" + relative) else { return false }
        if saved.isDirectory {
            folders.paths.insert(relative)
            return BoxFolder.with(relative, in: boxRoot, making: .like(savedRoot), made: folders) { _ in true }
        }
        return copy(
            relative, from: savedRoot, to: boxRoot, as: relative, folders: .like(savedRoot), replacing: true,
            made: folders)
    }

    /// Copies the file or link at `from/relative` to `to/name`. Replacing
    /// writes a new name and renames it over `name`; otherwise `name` must
    /// not exist yet.
    static func copy(
        _ relative: String, from source: String, to destination: String, as name: String,
        folders: BoxFolder.Making, replacing: Bool, made: BoxFolder.Made? = nil
    ) -> Bool {
        BoxFolder.with(BoxPath.parent(relative), in: source, making: .existing) { from in
            BoxFolder.with(BoxPath.parent(name), in: destination, making: folders, made: made) { into in
                place(BoxPath.name(relative), from: from, as: BoxPath.name(name), into: into, replacing: replacing)
            }
        }
    }

    private static func place(_ name: String, from source: Int32, as target: String, into folder: Int32, replacing: Bool) -> Bool {
        var info = stat()
        guard fstatat(source, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        let written = replacing ? unfinishedPrefix + UUID().uuidString : target
        let made: Bool
        switch info.st_mode & S_IFMT {
        case S_IFLNK:
            guard let link = BoxFileRead.linkTarget(name, in: source) else { return false }
            made = symlinkat(link, folder, written) == 0
        case S_IFREG:
            made = copyFile(name, from: source, as: written, into: folder, mode: info.st_mode & 0o7777)
        default:
            return false
        }
        guard made else { return false }
        guard replacing else { return true }
        guard renameat(folder, written, folder, target) == 0 else {
            unlinkat(folder, written, 0)
            return false
        }
        return true
    }

    private static func copyFile(_ name: String, from source: Int32, as target: String, into folder: Int32, mode: mode_t) -> Bool {
        guard let input = OwnedDescriptor(openat(source, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)) else { return false }
        var info = stat()
        guard fstat(input.raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        guard let output = OwnedDescriptor(
            openat(folder, target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        else { return false }
        var copied = if case .copied = copyAll(from: input.raw, to: output.raw) { true } else { false }
        // The create mode is masked by the umask; set the one asked for.
        if fchmod(output.raw, mode) != 0 { copied = false }
        if output.close() == false { copied = false }
        if copied == false { unlinkat(folder, target, 0) }
        return copied
    }

    /// Removes a file, link or special file; a name already gone is fine.
    static func removeName(_ relative: String, boxRoot: String) -> Bool {
        BoxFolder.with(BoxPath.parent(relative), in: boxRoot, making: .existing, missingIsFine: true) { folder in
            let name = BoxPath.name(relative)
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
            guard info.st_mode & S_IFMT != S_IFDIR else { return false }
            return unlinkat(folder, name, 0) == 0
        }
    }

    /// Removes an empty folder; one already gone is fine.
    static func removeFolder(_ relative: String, boxRoot: String) -> Bool {
        BoxFolder.with(BoxPath.parent(relative), in: boxRoot, making: .existing, missingIsFine: true) { folder in
            let name = BoxPath.name(relative)
            var info = stat()
            guard fstatat(folder, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
            guard info.st_mode & S_IFMT == S_IFDIR else { return false }
            return unlinkat(folder, name, AT_REMOVEDIR) == 0
        }
    }
}

/// Paths relative to a tree root, split by hand: `NSString`'s path
/// methods trap on some short names on Linux, and normalise away what
/// rv must refuse.
enum BoxPath {
    /// Everything before the last `/`; empty at the top.
    static func parent(_ relative: String) -> String {
        guard let slash = relative.lastIndex(of: "/") else { return "" }
        return String(relative[..<slash])
    }

    /// Everything after the last `/`.
    static func name(_ relative: String) -> String {
        guard let slash = relative.lastIndex(of: "/") else { return relative }
        return String(relative[relative.index(after: slash)...])
    }

    /// The folder names on the way, or nil for `.`, `..`, an empty name or
    /// a NUL, none of which a tree walk ever yields.
    static func parts(_ relative: String) -> [String]? {
        guard relative.isEmpty == false else { return [] }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.allSatisfy({ $0.isEmpty == false && $0 != "." && $0 != ".." && $0.contains("\0") == false })
        else { return nil }
        return parts
    }
}

/// A folder under a tree root, reached one name at a time from a held
/// descriptor, never through a link.
enum BoxFolder {
    enum Making {
        /// Every folder must already be there.
        case existing
        /// Missing folders are made owner-only and reported to `made`; the
        /// caller gives each the mode the same folder has under this root
        /// once everything inside it is in place.
        case like(String)
        /// Missing folders are made owner-only (the trash).
        case `private`
    }

    /// The folders a run made, relative to the root it made them in.
    final class Made {
        var paths: Set<String> = []
    }

    /// Runs `body` with a descriptor for `root/relative`; false when a
    /// name on the way is not a real folder or can't be made.
    /// `missingIsFine` makes a missing folder a success without `body`.
    static func with(
        _ relative: String, in root: String, making: Making, missingIsFine: Bool = false, made: Made? = nil,
        _ body: (Int32) -> Bool
    ) -> Bool {
        guard root.contains("\0") == false, let parts = BoxPath.parts(relative) else { return false }
        guard var folder = OwnedDescriptor(open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) else { return false }
        var path = ""
        for part in parts {
            path = path.isEmpty ? part : path + "/" + part
            if let next = OwnedDescriptor(openat(folder.raw, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)) {
                folder = next
                continue
            }
            guard errno == ENOENT else { return false }
            if case .existing = making { return missingIsFine }
            guard let next = make(part, in: folder.raw) else { return false }
            if case .like = making { made?.paths.insert(path) }
            folder = next
        }
        return body(folder.raw)
    }

    /// `mkdirat` owner-only, then the folder opened.
    private static func make(_ name: String, in parent: Int32) -> OwnedDescriptor? {
        guard mkdirat(parent, name, 0o700) == 0,
            let made = OwnedDescriptor(openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)),
            // mkdirat's mode is masked by the umask; owner-only is the point.
            fchmod(made.raw, 0o700) == 0
        else { return nil }
        return made
    }
}

extension BoxHomeStep {
    /// The path the step acts on.
    public var relative: String {
        switch self {
        case .trash(let relative), .restore(let relative), .remove(let relative),
            .removeFolder(let relative):
            relative
        case .placeBeside(_, let name):
            name
        }
    }
}
