#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVUndo

/// Copies of files outside the project that a write rv let run replaced
/// (`cp report.pdf ~/Downloads/report.pdf`), and putting them back.
@Suite("Undo outside the project")
struct UndoOutsideTests {
    /// The store sits in its own config folder (`<scratch>/config/undo`), so
    /// the files a test writes elsewhere in the scratch are not rv's own.
    static func store(_ scratch: Scratch) -> UndoStore {
        // rv's config folder exists on every install; the store is made in it.
        try? FileManager.default.createDirectory(atPath: scratch.path("config"), withIntermediateDirectories: true)
        return UndoStore(root: URL(fileURLWithPath: scratch.path("config/undo")))
    }

    static func request(_ paths: [String], cwd: String) -> UndoRequest {
        UndoRequest(
            target: .outsidePaths(paths.map { UndoPath(path: $0) }), cwd: cwd,
            command: "cp report.pdf ~/Downloads/report.pdf", host: "codex", reason: .watched)
    }

    @Test("an overwrite outside the project keeps the old file, and undo puts it back beside the agent's")
    func overwriteRoundTrip() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/Downloads/report.pdf", "old report", mode: 0o640)
        let store = Self.store(scratch)
        let target = scratch.path("home/Downloads/report.pdf")
        let kept = UndoKeeper.keep(Self.request([target], cwd: scratch.path("home")), in: store, clones: false)
        #expect(kept.kind == .outside, "\(kept.notes)")
        #expect(kept.paths == [target])
        #expect(kept.repoRoot.isEmpty)
        #expect(kept.notes.isEmpty)
        #expect(store.list().map(\.id) == [kept.id])
        // The agent's write lands.
        try scratch.write("home/Downloads/report.pdf", "agent report")
        let outcome = try UndoRestore.restore(kept, from: store, into: "")
        #expect(outcome == .putBack([UndoPutBack(path: target, beside: "report.pdf.from-agent")]))
        #expect(scratch.read("home/Downloads/report.pdf") == "old report")
        #expect(scratch.mode("home/Downloads/report.pdf") == 0o640)
        #expect(scratch.read("home/Downloads/report.pdf.from-agent") == "agent report")
        // Again: the first `.from-agent` is never overwritten.
        try scratch.write("home/Downloads/report.pdf", "agent again")
        let again = try UndoRestore.restore(kept, from: store, into: "")
        #expect(again == .putBack([UndoPutBack(path: target, beside: "report.pdf.from-agent-2")]))
        #expect(scratch.read("home/Downloads/report.pdf.from-agent") == "agent report")
        #expect(scratch.read("home/Downloads/report.pdf.from-agent-2") == "agent again")
    }

    @Test("a brand-new file replaces nothing, so nothing is recorded")
    func newFileKeepsNone() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/Downloads/.keep", "")
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(
            Self.request([scratch.path("home/Downloads/new.pdf")], cwd: scratch.path("home")), in: store)
        #expect(kept.kind == .skipped)
        #expect(kept.notes == [UndoOutside.nothingReplacedNote])
        #expect(store.list().isEmpty)
    }

    @Test("a link at the target is never followed: no copy of what it points at, a note instead")
    func linkNotFollowed() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/secret-ish.txt", "do not copy")
        try FileManager.default.createDirectory(atPath: scratch.path("home/Downloads"), withIntermediateDirectories: true)
        #expect(symlink(scratch.path("home/secret-ish.txt"), scratch.path("home/Downloads/report.pdf")) == 0)
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(
            Self.request([scratch.path("home/Downloads/report.pdf")], cwd: scratch.path("home")), in: store)
        #expect(kept.kind == .skipped)
        #expect(kept.notes == [UndoOutside.linkNote(scratch.path("home/Downloads/report.pdf"))])
        let data = store.root.appendingPathComponent(kept.id).appendingPathComponent("data")
        #expect(FileManager.default.fileExists(atPath: data.path) == false)
    }

    @Test("over the size limit: skipped with a one-line note, nothing copied")
    func overLimitSkips() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/big.bin", String(repeating: "x", count: 4096))
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(
            Self.request([scratch.path("home/big.bin")], cwd: scratch.path("home")), in: store, maxBytes: 1024)
        #expect(kept.kind == .skipped)
        #expect(kept.notes == [UndoSkip.tooBig(bytes: 4096).note])
        #expect(store.list().first?.notes == kept.notes)
    }

    @Test("secrets files and rv's own folder are never copied")
    func protectedNeverCopied() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/.ssh/config", "Host *")
        try scratch.write("config/policy.json", "{}")
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(
            Self.request([scratch.path("home/.ssh/config"), scratch.path("config/policy.json")], cwd: scratch.path("home")),
            in: store)
        #expect(kept.kind == .skipped)
        #expect(kept.notes.count == 2)
        #expect(kept.notes.allSatisfy { $0.hasPrefix("Not copied:") })
    }

    @Test("a forged record pointing at ~/.ssh, rv's folder, a .git folder or a relative path is refused")
    func forgedRecordRefused() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/Downloads/report.pdf", "old")
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(
            Self.request([scratch.path("home/Downloads/report.pdf")], cwd: scratch.path("home")), in: store,
            clones: false)
        #expect(kept.kind == .outside)
        var forged = kept
        forged.paths = [scratch.path("home/.ssh/authorized_keys")]
        #expect(throws: UndoRestoreRefusal.oddPath(scratch.path("home/.ssh/authorized_keys"))) {
            try UndoRestore.restore(forged, from: store, into: "")
        }
        #expect(FileManager.default.fileExists(atPath: scratch.path("home/.ssh/authorized_keys")) == false)
        forged.paths = [scratch.path("config/policy.json")]
        #expect(throws: UndoRestoreRefusal.oddPath(scratch.path("config/policy.json"))) {
            try UndoRestore.restore(forged, from: store, into: "")
        }
        for odd in ["home/report.pdf", scratch.path("repo/.git/hooks/pre-commit"), scratch.path("home/../x")] {
            forged.paths = [odd]
            #expect(throws: UndoRestoreRefusal.notOurs) { try UndoRestore.restore(forged, from: store, into: "") }
        }
        // A folder on the way that is now a link into ~/.ssh is refused too.
        try FileManager.default.removeItem(atPath: scratch.path("home/Downloads/report.pdf"))
        try FileManager.default.removeItem(atPath: scratch.path("home/Downloads"))
        try FileManager.default.createDirectory(atPath: scratch.path("home/.ssh"), withIntermediateDirectories: true)
        #expect(symlink(scratch.path("home/.ssh"), scratch.path("home/Downloads")) == 0)
        #expect(throws: UndoRestoreRefusal.io(UndoSkip.secret(scratch.path("home/Downloads/report.pdf")).note)) {
            try UndoRestore.restore(kept, from: store, into: "")
        }
        #expect(FileManager.default.fileExists(atPath: scratch.path("home/.ssh/report.pdf")) == false)
    }

    @Test("a file inside the repository is not an outside copy")
    func insideRepositoryIgnored() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("repo/notes.txt", "notes")
        try FileManager.default.createDirectory(atPath: scratch.path("repo/.git"), withIntermediateDirectories: true)
        let store = Self.store(scratch)
        let kept = UndoKeeper.keep(Self.request([scratch.path("repo/notes.txt")], cwd: scratch.path("repo")), in: store)
        #expect(kept.notes == [UndoOutside.nothingReplacedNote])
        #expect(store.list().isEmpty)
    }

    @Test("a file in a folder rv cannot open is a note, never `nothing was there`", .enabled(if: getuid() != 0, "root opens any folder"))
    func unreadableFolder() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.write("home/d/f.txt", "old")
        let folder = scratch.path("home/d")
        try scratch.write("home/d/in/g.txt", "old")
        try FileManager.default.createSymbolicLink(
            atPath: scratch.path("home/link"), withDestinationPath: folder + "/in")
        defer { chmod(folder, 0o700) }
        let store = Self.store(scratch)
        func keep(_ name: String) -> UndoManifest {
            UndoKeeper.keep(Self.request([folder + "/" + name], cwd: scratch.path("home")), in: store)
        }
        // The command can write in it, so the old file would be gone.
        #expect(chmod(folder, 0o311) == 0)
        #expect(keep("f.txt").notes == [UndoSkip.io(UndoKeeper.realPath(folder) ?? folder, errno: EACCES).note])
        #expect(UndoKeeper.keptWholly(keep("f.txt")) == false)
        #expect(keep("new.txt").notes == [UndoOutside.nothingReplacedNote], "a new file still loses nothing")
        // rv cannot even look: not knowing is not `nothing`.
        #expect(chmod(folder, 0o200) == 0)
        #expect(UndoKeeper.keptWholly(keep("f.txt")) == false)
        #expect(UndoKeeper.keptWholly(keep("../link/g.txt")) == false, "nor through a link")
        #expect(chmod(folder, 0o700) == 0)
        #expect(keep("gone/f.txt").notes == [UndoOutside.nothingReplacedNote])
    }
}
