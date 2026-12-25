import Foundation
import Testing
@testable import RVIsolation

/// Whether two git indexes stage the same, read from the files git writes.
@Suite("Git index")
struct GitIndexTests {
    @Test(arguments: [
        ("index", false), (".git/index", true), ("vendor/lib/.git/index", true), (".git/modules/a/b/index", true),
        (".git/worktrees/one/index", true), (".git/refs/heads/index", false), ("src/index", false), (".git/index.lock", false),
    ])
    func whereGitKeepsOne(path: String, isOne: Bool) {
        #expect(GitIndex.isIndex(path) == isOne)
    }

    @Test(arguments: [
        (".git/logs/HEAD", true), (".git/logs/refs/heads/main", true), (".git/worktrees/one/logs/HEAD", true),
        (".git/COMMIT_EDITMSG", true), (".git/FETCH_HEAD", true), (".git/HEAD", false), (".git/refs/heads/logs", false),
        (".git/refs/heads/ORIG_HEAD", false), (".git/hooks/pre-commit", false), ("logs/HEAD", false),
    ])
    func whatGitOnlyNotes(path: String, isNote: Bool) {
        #expect(GitNotes.isNote(path) == isNote)
    }

    /// Every way git writes one, the ids of both lengths included.
    @Test(arguments: [["2"], ["3"], ["4"], ["2", "--object-format=sha256"], ["4", "--object-format=sha256"]])
    func lookingStagesNothing(options: [String]) throws {
        let repository = try Repository(version: options[0], options: Array(options.dropFirst()))
        defer { repository.remove() }
        let first = try #require(try repository.staged())
        let bytes = try repository.index()
        // Another time and another file under the name: git notes both.
        try repository.write("a", "one\n")
        try repository.git("update-index", "--refresh")
        #expect(try repository.index() != bytes)
        #expect(try repository.staged() == first)

        try repository.write("a", "two\n")
        try repository.git("add", "a")
        let second = try #require(try repository.staged())
        #expect(second != first)
        try repository.git("update-index", "--chmod=+x", "a")
        let third = try #require(try repository.staged())
        #expect(third != second)
        try repository.git("mv", "folder/b", "folder/c")
        #expect(try repository.staged() != third)
    }

    @Test func aConflictAndAnEmptyIndexCanBeRead() throws {
        let repository = try Repository(version: "2")
        defer { repository.remove() }
        try repository.git("checkout", "-qb", "other")
        try repository.write("a", "theirs\n")
        try repository.git("commit", "-qam", "theirs")
        try repository.git("checkout", "-q", "-")
        try repository.write("a", "mine\n")
        try repository.git("commit", "-qam", "mine")
        let before = try #require(try repository.staged())
        try repository.git("merge", "other", expecting: 1)
        #expect(try #require(try repository.staged()) != before)
        try repository.git("read-tree", "--empty")
        #expect(try repository.staged() != nil)
    }

    @Test func whatIsNoIndexIsNotRead() throws {
        let repository = try Repository(version: "2")
        defer { repository.remove() }
        let whole = try repository.index()
        #expect(GitIndex.digest([]) == nil)
        #expect(GitIndex.digest(Array("DIRC".utf8)) == nil)
        #expect(GitIndex.digest(Array(whole.dropLast())) == nil)
        #expect(GitIndex.digest(Array(whole.dropLast(20))) == nil)
        #expect(GitIndex.digest(whole + [0]) == nil)
        for cut in stride(from: 1, to: whole.count, by: 7) { #expect(GitIndex.digest(Array(whole[..<cut])) == nil) }
        // The rest of a split one is in another file.
        try repository.git("update-index", "--split-index")
        try repository.write("a", "two\n")
        try repository.git("add", "a")
        #expect(try repository.staged() == nil)
    }
}

/// A repository with two files, made with the git of this machine.
private struct Repository {
    let folder: URL

    init(version: String, options: [String] = []) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("rv-git-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try write("a", "one\n")
        try write("folder/b", "one\n")
        try git(["init", "-q"] + options)
        try git("add", "-A")
        // Version 3 is version 2 with more flags, and git picks it for them.
        try git("update-index", "--index-version", version == "3" ? "2" : version)
        if version == "3" { try git("update-index", "--skip-worktree", "folder/b") }
        try git("commit", "-qm", "first")
        #expect(try index()[7] == UInt8(version))
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }

    func write(_ name: String, _ text: String) throws {
        try Data(text.utf8).write(to: folder.appendingPathComponent(name), options: .atomic)
    }

    func index() throws -> [UInt8] { [UInt8](try Data(contentsOf: folder.appendingPathComponent(".git/index"))) }

    func staged() throws -> String? { GitIndex.digest(try index()) }

    func git(_ arguments: String..., expecting status: Int32 = 0) throws { try git(arguments, expecting: status) }

    func git(_ arguments: [String], expecting status: Int32 = 0) throws {
        try GitFixture.run(folder.path, arguments, expecting: status)
    }
}
