import Foundation
import Testing
@testable import RVIsolation

#if os(macOS)
/// 19 Dec: doctor's one yes renames a set-aside folder back. Runs the real
/// move in a temporary home: free name, empty leftover folder, a folder
/// with files (never replaced), and a changed old name (never moved).
struct ParkedSavedPutBackTests {
    /// A home with `.rv-saved-<token>` holding a file and a git remote `proj`.
    static func home() throws -> (home: String, saved: String, original: String) {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-putback-\(UUID().uuidString)").resolvingSymlinksInPath().path
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12))
        let saved = home + "/.rv-saved-" + token
        try FileManager.default.createDirectory(atPath: saved + "/.git", withIntermediateDirectories: true)
        try "[remote \"origin\"]\n\turl = git@example.com:me/proj.git\n"
            .write(toFile: saved + "/.git/config", atomically: true, encoding: .utf8)
        try "work".write(toFile: saved + "/notes.txt", atomically: true, encoding: .utf8)
        return (home, saved, home + "/proj")
    }

    @Test func aFreeNameGetsTheFolderBack() throws {
        let (home, saved, original) = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let found = WorkspaceHosts.parkedSavedFolders(home: home).first { $0.path == saved }
        try #require(found != nil)
        #expect(found?.original == original)
        #expect(found?.guessed == true)
        #expect(found?.originalFree == true)
        #expect(WorkspaceHosts.putBack(saved: saved, original: original, home: home))
        #expect(FileManager.default.fileExists(atPath: saved) == false)
        #expect((try? String(contentsOfFile: original + "/notes.txt", encoding: .utf8)) == "work")
    }

    @Test func anEmptyLeftoverFolderIsReplaced() throws {
        let (home, saved, original) = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: false)
        #expect(WorkspaceHosts.putBack(saved: saved, original: original, home: home))
        #expect((try? String(contentsOfFile: original + "/notes.txt", encoding: .utf8)) == "work")
    }

    @Test func aFolderWithFilesIsNeverReplaced() throws {
        let (home, saved, original) = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        try FileManager.default.createDirectory(atPath: original, withIntermediateDirectories: false)
        try "mine".write(toFile: original + "/keep.txt", atomically: true, encoding: .utf8)
        #expect(WorkspaceHosts.parkedSavedFolders(home: home).first { $0.path == saved }?.originalFree == false)
        #expect(WorkspaceHosts.putBack(saved: saved, original: original, home: home) == false)
        #expect((try? String(contentsOfFile: original + "/keep.txt", encoding: .utf8)) == "mine")
        #expect((try? String(contentsOfFile: saved + "/notes.txt", encoding: .utf8)) == "work")
    }

    @Test func aDifferentNameThanShownIsNeverMoved() throws {
        let (home, saved, _) = try Self.home()
        defer { try? FileManager.default.removeItem(atPath: home) }
        #expect(WorkspaceHosts.putBack(saved: saved, original: home + "/elsewhere", home: home) == false)
        #expect(FileManager.default.fileExists(atPath: saved))
    }
}
#endif
