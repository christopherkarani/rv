#if os(Linux)
import Foundation
import Glibc
import RVIsolationCore
import Testing
@testable import RVIsolation

/// A project and a configuration folder of a test's own. CI runs these on
/// several file systems: `RV_COPY_TEST_PROJECTS` and `RV_COPY_TEST_COPIES`
/// say where each goes, and default to the temporary folder.
final class ProjectCopyFixture {
    let project: String
    let config: URL
    private let folders: [String]

    init() throws {
        let environment = ProcessInfo.processInfo.environment
        let temporary = FileManager.default.temporaryDirectory.path
        folders = [
            (environment["RV_COPY_TEST_PROJECTS"] ?? temporary) + "/rv-copy-\(UUID().uuidString)",
            (environment["RV_COPY_TEST_COPIES"] ?? temporary) + "/rv-copy-\(UUID().uuidString)",
        ]
        for folder in folders {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        project = URL(fileURLWithPath: folders[0]).resolvingSymlinksInPath().path + "/project"
        config = URL(fileURLWithPath: folders[1]).resolvingSymlinksInPath().appendingPathComponent("rv")
        try FileManager.default.createDirectory(atPath: project, withIntermediateDirectories: true)
    }

    deinit {
        for folder in folders {
            // Folders a test closed are opened again to be emptied.
            if let open = ProjectTree.openFolder(folder, in: AT_FDCWD) { _ = ProjectTree.removeContents(of: open.raw) }
            rmdir(folder)
        }
    }

    /// Beside the project, on its file system.
    var outside: String { (project as NSString).deletingLastPathComponent + "/outside" }

    func open() throws -> ProjectCopyBoundary {
        try ProjectCopyBoundary.open(project: project, configurationDirectory: config).get()
    }

    func write(_ relative: String, _ text: String, mode: mode_t = 0o644) throws {
        try Self.write(project + "/" + relative, text, mode: mode)
    }

    /// Writes as an agent's editor may: over the file, or beside it and then
    /// in its place.
    static func write(_ path: String, _ text: String, mode: mode_t? = nil, inPlace: Bool = true) throws {
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let target = inPlace ? path : path + ".new"
        let file = Glibc.open(target, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        try #require(file >= 0)
        defer { close(file) }
        try #require(Glibc.write(file, text, text.utf8.count) == text.utf8.count)
        if let mode { try #require(fchmod(file, mode) == 0) }
        if inPlace == false { try #require(rename(target, path) == 0) }
    }

    func text(_ relative: String) -> String? { Self.text(project + "/" + relative) }

    static func text(_ path: String) -> String? {
        FileManager.default.contents(atPath: path).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Every name under `root` with its kind, mode, content and inode: two
    /// equal states mean nothing was touched.
    static func state(_ root: String, inodes: Bool = true) -> [String: String] {
        guard let folder = ProjectTree.openFolder(root, in: AT_FDCWD) else { return [:] }
        var state: [String: String] = [:]
        read(folder.raw, prefix: "", inodes: inodes, into: &state)
        return state
    }

    private static func read(_ folder: Int32, prefix: String, inodes: Bool, into state: inout [String: String]) {
        guard let own = ProjectTree.openFolder(".", in: folder), case .names(let names) = directoryNames(own.raw) else {
            state[prefix] = "unreadable"
            return
        }
        for bytes in names {
            let name = String(decoding: bytes, as: UTF8.self)
            guard let info = ProjectTree.info(name, in: folder) else { continue }
            var words = [String(info.st_mode, radix: 8)]
            if inodes { words.append("inode \(info.st_ino)") }
            switch info.st_mode & S_IFMT {
            case S_IFREG:
                if let file = ProjectTree.openFile(name, in: folder),
                    let data = BoxFileRead.contents(descriptor: file.raw, limit: 1 << 27)
                {
                    words.append(String(decoding: data, as: UTF8.self))
                } else {
                    words.append("unreadable")
                }
            case S_IFLNK:
                words.append(ProjectTree.linkTarget(name, in: folder) ?? "unreadable")
            case S_IFDIR:
                if let child = ProjectTree.openFolder(name, in: folder) {
                    read(child.raw, prefix: prefix + name + "/", inodes: inodes, into: &state)
                }
            default:
                break
            }
            state[prefix + name] = words.joined(separator: " ")
        }
    }

    /// What a publish keeps in the project while it runs.
    var rollbacks: [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: project)) ?? [])
            .filter { $0.hasPrefix(ProjectTree.rollbackPrefix) }
    }

    /// The copies in the configuration folder, by name.
    var copies: [String] {
        let boxes = CageImagePlan.folder(configurationDirectory: config).path
        return ((try? FileManager.default.subpathsOfDirectory(atPath: boxes)) ?? [])
            .filter { $0.split(separator: "/").count == 2 }.map { ($0 as NSString).lastPathComponent }
    }
}
#endif
