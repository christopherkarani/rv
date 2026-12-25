import Foundation
import RVIsolationCore
import Testing

/// The one rename rv publishes a project with, on both systems.
@Suite struct PlatformRenameTests {
    private func scratch() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-rename-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func aFreeNameIsTaken() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old"), new = folder.appendingPathComponent("new")
        try Data("mine".utf8).write(to: old)
        #expect(renameToNewName(old.path, to: new.path) == 0)
        #expect(try Data(contentsOf: new) == Data("mine".utf8))
        #expect(FileManager.default.fileExists(atPath: old.path) == false)
    }

    /// A file, an empty folder and a link that leads nowhere all count.
    @Test(arguments: ["file", "folder", "link"])
    func aTakenNameIsNeverReplaced(kind: String) throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let old = folder.appendingPathComponent("old"), new = folder.appendingPathComponent("new")
        switch kind {
        case "file": try Data("theirs".utf8).write(to: new)
        case "folder": try FileManager.default.createDirectory(at: new, withIntermediateDirectories: false)
        default: try FileManager.default.createSymbolicLink(atPath: new.path, withDestinationPath: "nowhere")
        }
        if kind == "folder" {
            try FileManager.default.createDirectory(at: old, withIntermediateDirectories: false)
        } else {
            try Data("mine".utf8).write(to: old)
        }
        let status = renameToNewName(old.path, to: new.path)
        let failure = errno
        #expect(status == -1 && failure == EEXIST)
        #expect(FileManager.default.fileExists(atPath: old.path))
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["new", "old"])
    }

    @Test func namesAreLookedUpInTheOpenFolders() throws {
        let folder = try scratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["a", "b"] {
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent(name), withIntermediateDirectories: false)
        }
        try Data("x".utf8).write(to: folder.appendingPathComponent("a/one"))
        let from = open(folder.appendingPathComponent("a").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let to = open(folder.appendingPathComponent("b").path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        defer { [from, to].forEach { _ = close($0) } }
        try #require(from >= 0 && to >= 0)
        #expect(renameToNewName("one", in: from, to: "two", under: to) == 0)
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("b/two").path))
    }
}
