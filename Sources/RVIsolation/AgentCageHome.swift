#if os(Linux)
import Foundation
import Glibc
import RVIsolationCore

/// The home an agent has for one run in the lighter box, in rv's own
/// folder: `cage/<project>-<run>`. The name is short, because a program's
/// sockets in its `$TMPDIR` have at most 107 letters for their whole path.
enum AgentCageHome {
    static let folderName = "cage"

    /// A new one's path, in a folder only the owner opens. Nothing is there
    /// yet (`RuntimeResourceManifest.stage` makes it).
    static func path(configuration: URL, project: String) -> String? {
        guard let root = root(configuration: configuration, making: .private), let prefix = prefix(project) else {
            return nil
        }
        return "\(root)/\(prefix)\(UUID().uuidString.lowercased().prefix(6))"
    }

    /// Removes what earlier runs in `project` left, after a crash. The caller
    /// holds the project: no box of its is open.
    static func sweep(configuration: URL, project: String) {
        guard let root = root(configuration: configuration, making: .existing), let prefix = prefix(project),
            let names = try? FileManager.default.contentsOfDirectory(atPath: root)
        else { return }
        for name in names where name.hasPrefix(prefix) { _ = remove("\(root)/\(name)") }
    }

    /// Everything in it, whatever modes the agent gave it. True also when it
    /// is not there.
    static func remove(_ path: String) -> Bool {
        let (parent, name) = ((path as NSString).deletingLastPathComponent, (path as NSString).lastPathComponent)
        guard let folder = OwnedDescriptor(open(parent, O_RDONLY | O_DIRECTORY | O_CLOEXEC)) else {
            return errno == ENOENT
        }
        guard let home = ProjectTree.openFolder(name, in: folder.raw) else { return errno == ENOENT }
        return ProjectTree.removeContents(of: home.raw) && unlinkat(folder.raw, name, AT_REMOVEDIR) == 0
    }

    private static func prefix(_ project: String) -> String? {
        BoxProjectIdentity.id(forCanonicalProject: project).map { "\($0.rawValue.prefix(10))-" }
    }

    private static func root(configuration: URL, making: BoxFolder.Making) -> String? {
        guard case .path(let path) = posixRealpathRead(configuration.path),
            BoxFolder.with(folderName, in: path, making: making, { _ in true })
        else { return nil }
        return "\(path)/\(folderName)"
    }
}
#endif
