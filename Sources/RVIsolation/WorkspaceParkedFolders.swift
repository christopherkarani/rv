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
    /// Nothing exists at `original` now, so putting it back replaces nothing.
    public var originalFree: Bool

    public init(path: String, modified: Date?, original: String? = nil, originalFree: Bool = false) {
        self.path = path
        self.modified = modified
        self.original = original
        self.originalFree = original != nil && originalFree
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
        original: (String) -> String? = { _ in nil },
        exists: (String) -> Bool = { _ in true }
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
                    path: path, modified: modified(path), original: was,
                    originalFree: was.map { exists($0) == false } ?? false))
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
                ParkedSavedFolder.original(
                    saved: path, recorded: recorded[path],
                    marker: try? String(contentsOfFile: orphanMarkerPath(forSaved: path), encoding: .utf8))
            },
            exists: pathExists)
    }

    /// `lstat` sees something at `path`, a dangling link included; any
    /// error but "no such file" counts as something there.
    static func pathExists(_ path: String) -> Bool {
        var node = stat()
        if lstat(path, &node) == 0 { return true }
        return errno != ENOENT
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
        let moved = saved.withCString { from in
            original.withCString { to in renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 }
        }
        if moved { retireOrphanMarker(savedPath: saved) }
        return moved
    }
}
#endif
