#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain

/// One file `rv undo` put back outside the repository.
public struct UndoPutBack: Sendable, Equatable {
    /// Where the old file is again (absolute).
    public var path: String
    /// What the agent's version is called now, beside it (`report.pdf.from-agent`).
    /// Nil when nothing was there any more.
    public var beside: String?

    public init(path: String, beside: String?) {
        self.path = path
        self.beside = beside
    }
}

/// Copies of files outside the repository that a write rv let run
/// replaced (`cp a ~/Downloads/report.pdf`, `> ~/notes.txt`, `mv a ~/x`).
/// Each kept file is `data/<n>/<name>` in its copy, and the manifest's
/// `paths[n]` is where it came from. Same limits as every copy; a link is
/// never followed, a file with other hard links, a secrets file or
/// anything in rv's own folder is never copied, and only plain files that
/// exist are kept: a new file loses nothing, so it records nothing.
enum UndoOutside {
    /// What the agent's version is renamed to when the old one comes back.
    static let agentSuffix = ".from-agent"

    static let nothingReplacedNote = "Nothing was there yet, so the write replaced nothing."

    static func linkNote(_ path: String) -> String {
        "Not copied: \(path) is a link, and rv never follows one."
    }

    /// A file found to keep (descriptors are reopened when it is copied).
    private struct Found {
        var path: String
        var parent: String
        var name: String
        var info: stat
        var bytes: UInt64 { UInt64(max(0, info.st_size)) }
    }

    /// Keeps the outside files `paths` names into `manifest` (which has
    /// its id, command and reason). Writes nothing when no file was there.
    /// With `keepsWhatFits` a file too big for the copy costs only itself.
    static func keep(
        _ paths: [UndoPath], manifest start: UndoManifest, store: UndoStore, deadline: ContinuousClock.Instant,
        maxBytes: UInt64, maxEntries: Int, clones: Bool, secrets: SecretPathCatalog, repository: String?,
        cwd: String, keepsWhatFits: Bool = false
    ) -> UndoManifest {
        var manifest = start
        // Outside copies belong to no repository; `rv undo` offers them
        // where the agent worked (`UndoManifest.scope`).
        manifest.repoRoot = ""
        manifest.scope = UndoKeeper.realPath(repository ?? cwd) ?? (repository ?? cwd)
        var notes: [String] = []
        var found: [Found] = []
        if paths.count > maxEntries {
            notes.append(UndoSkip.tooManyFiles(count: maxEntries).note)
        } else {
            found = look(paths, store: store, deadline: deadline, secrets: secrets, repository: repository, notes: &notes)
        }
        if found.isEmpty, notes.isEmpty {
            manifest.notes = [nothingReplacedNote]
            return manifest
        }
        if keepsWhatFits {
            var taken = UInt64(0)
            let fitting = found.filter { file in
                guard file.bytes <= maxBytes - taken else { return false }
                taken += file.bytes
                return true
            }
            if fitting.isEmpty == false {
                let small = Set(fitting.map(\.path))
                notes += found.filter { small.contains($0.path) == false }
                    .compactMap { UndoSkip.tooBig(bytes: $0.bytes).leavingOut($0.path) }
                found = fitting
            }
        }
        let bytes = found.reduce(UInt64(0)) { $0 + $1.bytes }
        if bytes > maxBytes {
            notes.append(UndoSkip.tooBig(bytes: bytes).note)
            found = []
        } else if found.isEmpty == false, let free = UndoTree.freeBytes(at: store.root.deletingLastPathComponent().path),
            free < bytes + UndoLimits.freeSpaceFloor {
            notes.append(UndoSkip.lowDisk(free: free).note)
            found = []
        }
        let copy: UndoFD
        do throws(UndoSkip) {
            copy = try store.makeCopy(id: manifest.id)
        } catch {
            manifest.notes = UndoKeeper.capped(notes + [error.note])
            return manifest
        }
        if found.isEmpty == false {
            do throws(UndoSkip) {
                let tally = try copyAll(found, into: copy, maxBytes: maxBytes, deadline: deadline, clones: clones)
                manifest.kind = .outside
                manifest.paths = found.map(\.path)
                manifest.tally = tally
                var fingerprint = UndoFingerprint()
                for file in found { fingerprint.add(file.path, file.info) }
                manifest.content = fingerprint.text
            } catch {
                // Half a copy is no copy: drop the data, keep the note.
                UndoRemove.tree(UndoStore.dataName, in: copy.raw, deadline: deadline)
                notes.append(error.note)
            }
        }
        manifest.notes = UndoKeeper.capped(notes)
        do {
            try store.writeManifest(manifest, in: copy)
            store.removeSame(as: manifest, deadline: deadline)
        } catch {
            store.remove(id: manifest.id, deadline: deadline)
        }
        return manifest
    }

    /// The plain files there now, checked and measured; what cannot be
    /// kept is a note. Parent folders are resolved (`/tmp` is
    /// `/private/tmp` on macOS), the last name never is.
    private static func look(
        _ paths: [UndoPath], store: UndoStore, deadline: ContinuousClock.Instant, secrets: SecretPathCatalog,
        repository: String?, notes: inout [String]
    ) -> [Found] {
        let realRepository = repository.flatMap(UndoKeeper.realPath)
        var found: [Found] = []
        var seen = Set<String>()
        for path in paths {
            guard ContinuousClock.now < deadline else {
                notes.append(UndoSkip.outOfTime.note)
                return []
            }
            if path.isSecret {
                notes.append(UndoSkip.secret(path.path).note)
                continue
            }
            let normalized = UndoPlan.lexicallyNormalized(path.path)
            let name = (normalized as NSString).lastPathComponent
            guard name.isEmpty == false, name != "/", name != ".", name != ".." else { continue }
            let written = (normalized as NSString).deletingLastPathComponent
            guard let parent = UndoKeeper.realPath(written) else {
                if let code = problem(readingInfoOf: written) { notes.append(UndoSkip.io(path.path, errno: code).note) }
                continue
            }
            let full = parent == "/" ? "/" + name : parent + "/" + name
            if let realRepository, full == realRepository || full.hasPrefix(realRepository + "/") { continue }
            guard seen.insert(full).inserted else { continue }
            guard isPlaceable(full, store: store, secrets: secrets), isPlaceable(normalized, store: store, secrets: secrets)
            else {
                notes.append(UndoSkip.secret(path.path).note)
                continue
            }
            let folder: UndoFD
            do throws(UndoSkip) {
                folder = try UndoTree.openDirectory(parent)
            } catch {
                // The command may still write in a folder rv cannot open:
                // only a file that is not there loses nothing.
                var info = stat()
                if lstat(full, &info) == 0 || isGone(errno) == false { notes.append(error.note) }
                continue
            }
            var info = stat()
            guard fstatat(folder.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                let code = errno
                if isGone(code) == false { notes.append(UndoSkip.io(path.path, errno: code).note) }
                continue
            }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                guard info.st_nlink == 1 else {
                    notes.append(UndoSkip.hardLinked(path.path).note)
                    continue
                }
                found.append(Found(path: full, parent: parent, name: name, info: info))
            case S_IFLNK:
                notes.append(linkNote(path.path))
            default:
                // A folder (what lands in it is not known here), a pipe or
                // a device: nothing a copy of one file brings back.
                continue
            }
        }
        return found
    }

    /// Why `lstat` cannot read `path`; nil when it can, or nothing is there.
    private static func problem(readingInfoOf path: String) -> Int32? {
        var info = stat()
        guard lstat(path, &info) != 0 else { return nil }
        let code = errno
        return isGone(code) ? nil : code
    }

    /// The two errors that say nothing is there. Any other one says only
    /// that rv could not look.
    private static func isGone(_ code: Int32) -> Bool { code == ENOENT || code == ENOTDIR }

    private static func copyAll(
        _ found: [Found], into copy: borrowing UndoFD, maxBytes: UInt64, deadline: ContinuousClock.Instant,
        clones: Bool
    ) throws(UndoSkip) -> UndoTally {
        guard mkdirat(copy.raw, UndoStore.dataName, 0o700) == 0 else {
            throw .io(UndoStore.dataName, errno: errno)
        }
        let data = try UndoTree.openChild(UndoStore.dataName, in: copy, shown: UndoStore.dataName)
        var tally = UndoTally()
        for (number, file) in found.enumerated() {
            let slotName = String(number)
            guard mkdirat(data.raw, slotName, 0o700) == 0 else { throw .io(file.path, errno: errno) }
            let slot = try UndoTree.openChild(slotName, in: data, shown: file.path)
            let parent = try UndoTree.openDirectory(file.parent)
            let left = maxBytes - min(maxBytes, tally.bytes)
            tally.add(try copyOne(
                file.name, from: parent, to: slot, shown: file.path, limit: left, deadline: deadline, clones: clones))
        }
        return tally
    }

    /// Copies one plain file by descriptor: opened with `O_NOFOLLOW`, then
    /// checked (a plain file with no other hard links), made exclusively
    /// with no access and given the source's permission bits exactly.
    static func copyOne(
        _ name: String, from parent: borrowing UndoFD, to target: borrowing UndoFD, shown: String, limit: UInt64,
        deadline: ContinuousClock.Instant, clones: Bool
    ) throws(UndoSkip) -> UndoTally {
        let input = openat(parent.raw, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw .io(shown, errno: errno) }
        let from = UndoFD(input)
        var info = stat()
        guard fstat(from.raw, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .io(shown, errno: EINVAL) }
        guard info.st_nlink == 1 else { throw .hardLinked(shown) }
        let size = UInt64(max(0, info.st_size))
        guard size <= limit else { throw .tooBig(bytes: size) }
        var tally = UndoTally()
        tally.files = 1
        tally.entries = 1
        if clones, UndoClone.cloneFile(name, from: parent.raw, to: target.raw) {
            var made = stat()
            guard fstatat(target.raw, name, &made, AT_SYMLINK_NOFOLLOW) == 0, made.st_mode & S_IFMT == S_IFREG,
                made.st_nlink == 1
            else {
                UndoRemove.tree(name, in: target.raw, deadline: nil)
                throw .io(shown, errno: EINVAL)
            }
            tally.bytes = UInt64(max(0, made.st_size))
            tally.lines = nil
            return tally
        }
        let output = openat(target.raw, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0))
        guard output >= 0 else { throw .io(shown, errno: errno) }
        let to = UndoFD(output)
        let (bytes, lines) = try UndoTree.pump(from: from.raw, to: to.raw, shown: shown, limit: limit, deadline: deadline)
        guard fchmod(to.raw, mode_t(info.st_mode & 0o777)) == 0 else { throw .io(shown, errno: errno) }
        tally.bytes = bytes
        tally.lines = lines
        return tally
    }

    // MARK: Where a copy may come from or go back to

    /// An absolute path in the shape rv writes: normalized, not `/`, no
    /// `.git` folder on the way (a restored file there would be a hook).
    static func isPlainAbsolutePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path != "/", UndoPlan.lexicallyNormalized(path) == path else { return false }
        let components = path.split(separator: "/")
        guard components.count <= UndoLimits.maxDepth else { return false }
        return components.allSatisfy { $0.lowercased() != ".git" }
    }

    /// Whether rv may copy from, or put back to, `path`: a plain absolute
    /// path, not a secrets file, and not in rv's own folder (the store's
    /// parent, `~/.config/rv`), spelled or resolved.
    static func isPlaceable(_ path: String, store: UndoStore, secrets: SecretPathCatalog) -> Bool {
        guard isPlainAbsolutePath(path), secrets.firstMatch(of: path) == nil else { return false }
        let config = UndoPlan.lexicallyNormalized(store.root.deletingLastPathComponent().path)
        var roots = [config]
        if let real = UndoKeeper.realPath(config) { roots.append(real) }
        let folded = path.lowercased()
        return roots.allSatisfy { root in
            let root = root.lowercased()
            return folded != root && folded.hasPrefix(root + "/") == false
        }
    }

    // MARK: Restore

    /// Puts each kept file back where it came from. Whatever is there now
    /// (the agent's version) is renamed beside it first, exclusively
    /// (`report.pdf.from-agent`, then `-2`, ...), so nothing is ever
    /// overwritten. Every path is checked before anything changes; one
    /// that points anywhere odd refuses the whole restore.
    static func restore(
        _ manifest: UndoManifest, from store: UndoStore, secrets: SecretPathCatalog = .dayOne
    ) throws(UndoRestoreRefusal) -> [UndoPutBack] {
        guard manifest.paths.isEmpty == false else { throw .nothingKept }
        for path in manifest.paths where isPlaceable(path, store: store, secrets: secrets) == false {
            throw .oddPath(UndoText.plain(path))
        }
        var done: [UndoPutBack] = []
        do throws(UndoSkip) {
            let data = try UndoTree.openDirectory(store.dataDirectory(of: manifest).path)
            for (number, path) in manifest.paths.enumerated() {
                let name = (path as NSString).lastPathComponent
                guard let parent = UndoKeeper.realPath((path as NSString).deletingLastPathComponent) else {
                    throw UndoSkip.missing((path as NSString).deletingLastPathComponent)
                }
                // The folder may be a link now: where it leads is checked too.
                let full = parent == "/" ? "/" + name : parent + "/" + name
                guard isPlaceable(full, store: store, secrets: secrets) else {
                    throw UndoSkip.secret(path)
                }
                let slot = try UndoTree.openChild(String(number), in: data, shown: path)
                let folder = try UndoTree.openDirectory(parent)
                let beside = try moveAside(name, in: folder, shown: path)
                do throws(UndoSkip) {
                    _ = try copyOne(
                        name, from: slot, to: folder, shown: path, limit: .max, deadline: .now + .seconds(600),
                        clones: true)
                } catch {
                    if let beside { moveBack(beside, to: name, in: folder) }
                    throw error
                }
                done.append(UndoPutBack(path: path, beside: beside))
            }
        } catch {
            if done.isEmpty { throw .io(error.note) }
            throw .partly(done.map(\.path), error.note)
        }
        return done
    }

    /// Renames what is at `name`, a file or a link, to the first free
    /// `name.from-agent[-n]` (made exclusively under the new name, then the
    /// old one removed: never a rename over something). Nil when nothing is
    /// there.
    static func moveAside(_ name: String, in folder: borrowing UndoFD, shown: String) throws(UndoSkip) -> String? {
        guard UndoTree.exists(name, in: folder) else { return nil }
        for attempt in 1...99 {
            let beside = name + agentSuffix + (attempt == 1 ? "" : "-\(attempt)")
            if try rename(name, to: beside, in: folder, shown: shown) { return beside }
            guard errno == EEXIST else { throw .io(shown, errno: errno) }
        }
        throw .io(shown, errno: EEXIST)
    }

    static func moveBack(_ beside: String, to name: String, in folder: borrowing UndoFD) {
        do throws(UndoSkip) {
            _ = try rename(beside, to: name, in: folder, shown: name)
        } catch {
            // Both names are in the folder: the one asked for stays as it is.
        }
    }

    /// False, with `errno` set, when the new name could not be made.
    private static func rename(
        _ name: String, to other: String, in folder: borrowing UndoFD, shown: String
    ) throws(UndoSkip) -> Bool {
        var info = stat()
        guard fstatat(folder.raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return false }
        if info.st_mode & S_IFMT == S_IFLNK {
            // A link takes no second name everywhere (APFS): a new one.
            let target = try UndoTree.linkTarget(name, in: folder.raw, shown: shown)
            guard symlinkat(target, folder.raw, other) == 0 else { return false }
        } else {
            guard linkat(folder.raw, name, folder.raw, other, 0) == 0 else { return false }
        }
        guard unlinkat(folder.raw, name, 0) == 0 else {
            let code = errno
            _ = unlinkat(folder.raw, other, 0)
            throw .io(shown, errno: code)
        }
        return true
    }
}
