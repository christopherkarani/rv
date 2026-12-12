import Foundation
import RVDomain
import Testing
@testable import RVUndo

/// The copy kept before a checkout or restore of named paths
/// (`UndoTarget.gitPathspecs`): whole only when it covers every file the
/// command can overwrite, and `rv undo` puts the work back.
@Suite("Kept copies before a checkout of named paths", .enabled(if: hasGit))
struct UndoPathspecTests {
    /// A repo whose `main` holds `a.txt` and `Sources/x.swift`, and an
    /// `other` branch where `Sources/x.swift` differs and `Sources/new.swift`
    /// exists.
    func makeRepo(_ scratch: Scratch) throws {
        try scratch.makeRepo()
        try scratch.write("repo/Sources/x.swift", "main\n")
        try scratch.git(["add", "Sources/x.swift"])
        try scratch.git(["commit", "-q", "-m", "sources"])
        try scratch.git(["checkout", "-q", "-b", "other"])
        try scratch.write("repo/Sources/x.swift", "other\n")
        try scratch.write("repo/Sources/new.swift", "other new\n")
        try scratch.git(["add", "Sources"])
        try scratch.git(["commit", "-q", "-m", "other"])
        try scratch.git(["checkout", "-q", "main"])
    }

    @Test("git checkout -- <file>: the unsaved change is kept and comes back")
    func checkoutFileRoundTrip() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/a.txt", "one\nunsaved\n")
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["a.txt"], source: nil), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept))
        #expect(kept.kind == .git)

        try scratch.git(["checkout", "--", "a.txt"])
        #expect(scratch.read("repo/a.txt") == "one\n")

        let outcome = try UndoRestore.restore(kept, from: scratch.store, into: scratch.path("repo"))
        guard case .branch = outcome else { Issue.record("expected a branch, got \(outcome)"); return }
        #expect(scratch.read("repo/a.txt") == "one\nunsaved\n")
    }

    @Test("git checkout <ref> -- <folder> from a subfolder: every changed file under it comes back")
    func checkoutFolderFromRefRoundTrip() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/Sources/x.swift", "main\nunsaved\n")
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["../Sources"], source: "other"), cwd: scratch.path("repo/Sources")),
            in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept), "\(kept.notes)")

        try scratch.git(["checkout", "other", "--", "Sources"])
        #expect(scratch.read("repo/Sources/x.swift") == "other\n")
        try scratch.git(["commit", "-q", "-m", "took other's Sources"])

        _ = try UndoRestore.restore(kept, from: scratch.store, into: scratch.path("repo"))
        #expect(scratch.read("repo/Sources/x.swift") == "main\nunsaved\n")
        #expect(FileManager.default.fileExists(atPath: scratch.path("repo/Sources/new.swift")) == false)
    }

    @Test("an untracked file the source would overwrite: the copy is not whole")
    func untrackedOverwriteIsNotWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/Sources/new.swift", "the agent's own new file\n")
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["Sources"], source: "other"), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept) == false)
        #expect(kept.notes == [UndoSkip.untrackedOverwrite("Sources/new.swift").note])
        // From the index (no source), an untracked file is never touched.
        let fromIndex = UndoKeeper.keep(
            request(.gitPathspecs(["Sources"], source: nil), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(fromIndex))
    }

    @Test("a source git cannot find: no copy, so the command stops")
    func unknownSourceIsNotWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/a.txt", "changed\n")
        for source in ["no-such-branch", "--orphan", "a b"] {
            let kept = UndoKeeper.keep(
                request(.gitPathspecs(["a.txt"], source: source), cwd: scratch.path("repo")), in: scratch.store)
            #expect(UndoKeeper.keptWholly(kept) == false, "\(source)")
        }
    }

    @Test("the whole repository, a glob, pathspec magic, .git or a path outside: never whole")
    func pathspecsRvCannotVouchFor() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/a.txt", "changed\n")
        for pathspecs in [["."], ["./"], [".."], ["../elsewhere"], ["*.txt"], [":/"], [":(glob)a.txt"],
                          [".git/config"], ["a.txt", "."], [], ["Sources/.."], ["-p"]] {
            let kept = UndoKeeper.keep(
                request(.gitPathspecs(pathspecs, source: nil), cwd: scratch.path("repo")), in: scratch.store)
            #expect(UndoKeeper.keptWholly(kept) == false, "\(pathspecs)")
        }
    }

    @Test("over a limit: the copy is not whole")
    func overLimitIsNotWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/a.txt", String(repeating: "x", count: 4096))
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["a.txt"], source: nil), cwd: scratch.path("repo")), in: scratch.store,
            maxBytes: 1024)
        #expect(UndoKeeper.keptWholly(kept) == false)
    }

    @Test("nothing unsaved: whole, and nothing is recorded")
    func cleanTreeIsWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["a.txt"], source: "other"), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept))
        #expect(scratch.store.list().isEmpty)
    }
}
