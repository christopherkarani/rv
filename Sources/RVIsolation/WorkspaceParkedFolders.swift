import Foundation

/// A project folder rv renamed aside (`<parent>/.rv-saved-<token>`) while
/// its box was open, that no open box or attached image claims any more:
/// the box is gone and the files sit there, hidden by the dot. Only ever
/// found and shown, never moved or deleted here (N20, 14 Dec: five such
/// folders in Chris's home, from July on, that doctor never mentioned).
public struct ParkedSavedFolder: Sendable, Equatable {
    /// The full path of the `.rv-saved-*` folder.
    public var path: String
    /// When its contents last changed; nil when unreadable.
    public var modified: Date?

    public init(path: String, modified: Date?) {
        self.path = path
        self.modified = modified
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
        modified: (String) -> Date?
    ) -> [ParkedSavedFolder] {
        guard let claimedTokens else { return [] }
        var found: [ParkedSavedFolder] = []
        for (parent, names) in listing {
            for name in names {
                guard let token = token(name), claimedTokens.contains(token) == false else { continue }
                let path = (parent as NSString).appendingPathComponent(name)
                guard isDirectory(path) else { continue }
                found.append(ParkedSavedFolder(path: path, modified: modified(path)))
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
        if let directory = WorkspaceHostLocation.configurationDirectory() {
            let log = WorkspaceHostLocation.lifecycleLog(in: directory)
            for record in WorkspaceLifecycleLog.records(at: log) {
                parents.insert((record.originalPath as NSString).deletingLastPathComponent)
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
            })
    }
}
#endif
