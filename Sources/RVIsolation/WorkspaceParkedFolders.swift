import Foundation

/// A project folder rv renamed aside (`<parent>/.rv-saved-<token>`) while
/// its box was open, that no open box or attached image claims any more:
/// the box is gone and the files sit there, hidden by the dot. Found and
/// shown; never deleted. Doctor puts one back only where rv knows its old
/// name and nothing sits there now, after the person's yes (N20, 14 Dec:
/// five such folders in Chris's home, from July on, that doctor never
/// mentioned; 19 Dec: shown with no way to put them back).
public struct ParkedSavedFolder: Sendable, Equatable {
    /// The full path of the `.rv-saved-*` folder.
    public var path: String
    /// When its contents last changed; nil when unreadable.
    public var modified: Date?
    /// The folder it was before rv set it aside (same parent), when rv's
    /// lifecycle log or the folder's orphan marker says; nil when unknown.
    public var original: String?
    /// Nothing is at `original` now but, at most, an empty folder (the
    /// mount point a closed box left), so putting it back replaces nothing.
    public var originalFree: Bool
    /// `original` is named from the folder's own git remote or Swift
    /// package name, not from rv's records (19 Dec: Chris's four set-aside folders predate them).
    public var guessed: Bool

    public init(
        path: String, modified: Date?, original: String? = nil, originalFree: Bool = false, guessed: Bool = false
    ) {
        self.path = path
        self.modified = modified
        self.original = original
        self.originalFree = original != nil && originalFree
        self.guessed = original != nil && guessed
    }

    /// The package name in a `Package.swift` (`Package(name: "Hive"`), or
    /// nil: the first `name:` after `Package(`, a plain word only.
    public static func packageName(manifest: String) -> String? {
        guard let call = manifest.range(of: "Package(") else { return nil }
        let rest = manifest[call.upperBound...]
        guard let label = rest.range(of: "name:") else { return nil }
        let after = rest[label.upperBound...].drop { $0 == " " || $0 == "\t" || $0.isNewline }
        guard after.first == "\"" else { return nil }
        let name = after.dropFirst().prefix { $0 != "\"" && $0.isNewline == false }
        guard name.isEmpty == false, name.hasPrefix(".") == false, name.count < 100,
              name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) })
        else { return nil }
        return String(name)
    }

    /// The repository name in a git config's first remote `url`
    /// (`git@github.com:me/Hive.git` → `Hive`), or nil.
    public static func remoteName(gitConfig: String) -> String? {
        for raw in gitConfig.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("url"), let equals = line.firstIndex(of: "=") else { continue }
            guard line[..<equals].trimmingCharacters(in: .whitespaces) == "url" else { continue }
            var url = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            while url.hasSuffix("/") { url.removeLast() }
            if url.hasSuffix(".git") { url.removeLast(4) }
            let name = String(url.split(whereSeparator: { $0 == "/" || $0 == ":" }).last ?? "")
            guard name.isEmpty == false, name.hasPrefix(".") == false,
                  name.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0) })
            else { return nil }
            return name
        }
        return nil
    }

    /// The old name rv recorded for `saved`, only when it is a sibling with
    /// an ordinary name: never another parent, never a saved name, never a
    /// path with `..`. The lifecycle log wins over the orphan marker.
    public static func original(saved: String, recorded: String?, marker: String?) -> String? {
        let parent = (saved as NSString).deletingLastPathComponent
        for candidate in [recorded, marker].compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            let standard = (candidate as NSString).standardizingPath
            let name = (standard as NSString).lastPathComponent
            guard (standard as NSString).deletingLastPathComponent == parent, name.isEmpty == false,
                  name != "." && name != "..", name.hasPrefix(savedPrefix) == false, candidate.contains("/../") == false
            else { continue }
            return standard
        }
        return nil
    }

    /// `2E521242F740` from `.rv-saved-2E521242F740`, or nil for any other name.
    public static func token(_ name: String) -> String? {
        guard name.hasPrefix(savedPrefix), name.hasSuffix(orphanSuffix) == false else { return nil }
        let token = String(name.dropFirst(savedPrefix.count))
        return token.isEmpty ? nil : token
    }

    /// `ABC` from `rv-inode-ABC.sparseimage`, the token a box's image
    /// shares with the folder it set aside.
    public static func imageToken(_ imageName: String) -> String? {
        let name = (imageName as NSString).lastPathComponent
        guard name.hasPrefix("rv-inode-"), name.hasSuffix(".sparseimage") else { return nil }
        let token = String(name.dropFirst("rv-inode-".count).dropLast(".sparseimage".count))
        return token.isEmpty ? nil : token
    }

    static let savedPrefix = ".rv-saved-"
    static let orphanSuffix = ".rv-orphan"

    /// The parked folders among `listing` (parent → its entry names): a
    /// `.rv-saved-<token>` directory whose token no attached image or open
    /// box claims. An unknown claim list (nil) finds nothing: a folder a
    /// live box may still own is never called parked. Sorted by path.
    public static func find(
        listing: [String: [String]],
        claimedTokens: Set<String>?,
        isDirectory: (String) -> Bool,
        modified: (String) -> Date?,
        original: (String) -> (path: String, guessed: Bool)? = { _ in nil },
        isFree: (String) -> Bool = { _ in false }
    ) -> [ParkedSavedFolder] {
        guard let claimedTokens else { return [] }
        var found: [ParkedSavedFolder] = []
        for (parent, names) in listing {
            for name in names {
                guard let token = token(name), claimedTokens.contains(token) == false else { continue }
                let path = (parent as NSString).appendingPathComponent(name)
                guard isDirectory(path) else { continue }
                let was = original(path)
                found.append(ParkedSavedFolder(
                    path: path, modified: modified(path), original: was?.path,
                    originalFree: was.map { isFree($0.path) } ?? false, guessed: was?.guessed ?? false))
            }
        }
        return found.sorted { $0.path < $1.path }
    }
}

#if os(macOS)
extension WorkspaceHosts {
    /// Parked folders in `home` and beside every project rv's lifecycle
    /// log names. Read-only. Claims are every attached image and every
    /// image an unclosed box names; when attachments can't be read,
    /// nothing is reported.
    public static func parkedSavedFolders(home: String) -> [ParkedSavedFolder] {
        var parents: Set<String> = [home]
        var claimed: Set<String> = []
        var recorded: [String: String] = [:]
        if let directory = WorkspaceHostLocation.configurationDirectory() {
            let log = WorkspaceHostLocation.lifecycleLog(in: directory)
            for record in WorkspaceLifecycleLog.records(at: log) {
                parents.insert((record.originalPath as NSString).deletingLastPathComponent)
                if record.kind == .created, let saved = record.identity?.savedPath {
                    recorded[saved] = record.originalPath
                }
            }
            for paths in namedImages(lifecycleLog: log).values {
                claimed.formUnion(paths.compactMap(ParkedSavedFolder.imageToken))
            }
        }
        guard let attached = attachedImageNames() else { return [] }
        claimed.formUnion(attached.compactMap(ParkedSavedFolder.imageToken))
        var listing: [String: [String]] = [:]
        for parent in parents {
            listing[parent] = (try? FileManager.default.contentsOfDirectory(atPath: parent)) ?? []
        }
        return ParkedSavedFolder.find(
            listing: listing, claimedTokens: claimed,
            isDirectory: { path in
                var directory = ObjCBool(false)
                return FileManager.default.fileExists(atPath: path, isDirectory: &directory) && directory.boolValue
            },
            modified: { path in
                (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            },
            original: { path in
                if let known = ParkedSavedFolder.original(
                    saved: path, recorded: recorded[path],
                    marker: try? String(contentsOfFile: orphanMarkerPath(forSaved: path), encoding: .utf8)) {
                    return (known, false)
                }
                let remote = (try? String(contentsOfFile: path + "/.git/config", encoding: .utf8))
                    .flatMap(ParkedSavedFolder.remoteName(gitConfig:))
                let package = (try? String(contentsOfFile: path + "/Package.swift", encoding: .utf8))
                    .flatMap(ParkedSavedFolder.packageName(manifest:))
                guard let name = remote ?? package,
                      let guess = ParkedSavedFolder.original(
                          saved: path, recorded: ((path as NSString).deletingLastPathComponent as NSString)
                              .appendingPathComponent(name), marker: nil)
                else { return nil }
                return (guess, true)
            },
            isFree: { freeOrEmptyFolder($0) != nil })
    }

    /// Whether rv's box lifecycle log reads whole: missing (no history)
    /// or decoded with no torn or corrupt line. Any damage may hide a run
    /// that never finished.
    public static func lifecycleLogReadable() -> Bool {
        guard let directory = WorkspaceHostLocation.configurationDirectory() else { return false }
        return lifecycleLogWhole(WorkspaceLifecycleLog.load(at: WorkspaceHostLocation.lifecycleLog(in: directory)))
    }

    static func lifecycleLogWhole(_ load: WorkspaceLogLoad) -> Bool {
        switch load {
        case .missing: return true
        case .unreadable: return false
        case .decoded(let read): return read.tornTrailing == false && read.interiorCorruption == false
        }
    }

    /// Nothing at `path` (`.nothing`), or an empty real folder on the
    /// parent's own disk (`.emptyFolder`: the mount point a closed box
    /// left); nil for anything else, a link or a mounted volume included.
    enum FreeSpot { case nothing, emptyFolder }
    static func freeOrEmptyFolder(_ path: String) -> FreeSpot? {
        var node = stat()
        guard lstat(path, &node) == 0 else { return errno == ENOENT ? .nothing : nil }
        guard node.st_mode & S_IFMT == S_IFDIR else { return nil }
        var parent = stat()
        guard lstat((path as NSString).deletingLastPathComponent, &parent) == 0, parent.st_dev == node.st_dev,
              let names = try? FileManager.default.contentsOfDirectory(atPath: path)
        else { return nil }
        // Finder's .DS_Store alone still counts as empty.
        return names.allSatisfy { $0 == ".DS_Store" } ? .emptyFolder : nil
    }

    /// Puts one parked folder back under its old name, after the person's
    /// yes. Looked up again first: only a folder still parked, with the
    /// same old name, and nothing there now moves. The rename is exclusive
    /// (`RENAME_EXCL`), so a folder that appeared since is never replaced.
    /// Nothing is deleted; the orphan marker is retired once it moved.
    public static func putBack(saved: String, original: String, home: String) -> Bool {
        guard let folder = parkedSavedFolders(home: home).first(where: { $0.path == saved }),
              folder.original == original, folder.originalFree
        else { return false }
        func rename() -> Bool {
            saved.withCString { from in
                original.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 }
            }
        }
        var moved = false
        switch freeOrEmptyFolder(original) {
        case .nothing:
            moved = rename()
        case .emptyFolder:
            // rmdir only takes an empty folder; .DS_Store goes first.
            try? FileManager.default.removeItem(atPath: original + "/.DS_Store")
            guard rmdir(original) == 0 else { return false }
            moved = rename()
            if moved == false { _ = mkdir(original, 0o755) }
        case nil:
            return false
        }
        if moved { retireOrphanMarker(savedPath: saved) }
        return moved
    }
}
#endif
