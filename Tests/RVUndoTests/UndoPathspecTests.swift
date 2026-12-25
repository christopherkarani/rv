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

    @Test("an untracked file where the source has a folder: the copy is not whole")
    func untrackedFileInAFoldersWay() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.git(["checkout", "-q", "other"])
        try scratch.write("repo/d/f", "other's d/f\n")
        try scratch.git(["add", "d"])
        try scratch.git(["commit", "-q", "-m", "d"])
        try scratch.git(["checkout", "-q", "main"])
        try scratch.write("repo/d", "the agent's own file d\n")
        for pathspecs in [["d"], ["d/f"]] {
            let kept = UndoKeeper.keep(
                request(.gitPathspecs(pathspecs, source: "other"), cwd: scratch.path("repo")), in: scratch.store)
            #expect(UndoKeeper.keptWholly(kept) == false, "\(pathspecs)")
            #expect(kept.notes == [UndoSkip.untrackedOverwrite("d").note], "\(pathspecs): \(kept.notes)")
        }
    }

    @Test("a submodule in the index or the source: the copy is not whole")
    func submoduleIsNotWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        let head = try scratch.git(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        try scratch.git(["checkout", "-q", "other"])
        try scratch.git(["update-index", "--add", "--cacheinfo", "160000,\(head),sub"])
        try scratch.git(["commit", "-q", "-m", "a submodule"])
        try scratch.git(["checkout", "-q", "main"])
        let fromSource = UndoKeeper.keep(
            request(.gitPathspecs(["sub"], source: "other"), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(fromSource) == false, "\(fromSource.notes)")
        try scratch.git(["checkout", "-q", "other"])
        let fromIndex = UndoKeeper.keep(
            request(.gitPathspecs(["sub"], source: nil), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(fromIndex) == false, "\(fromIndex.notes)")
    }

    @Test("submodule.recurse on: the copy is not whole")
    func submoduleRecurseIsNotWhole() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        try scratch.write("repo/a.txt", "changed\n")
        try scratch.git(["config", "submodule.recurse", "true"])
        let kept = UndoKeeper.keep(
            request(.gitPathspecs(["a.txt"], source: nil), cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept) == false, "\(kept.notes)")
    }

    @Test("a skip-worktree or assume-unchanged entry: the copy is not whole")
    func hiddenEntriesAreNotWhole() throws {
        for flag in ["--skip-worktree", "--assume-unchanged"] {
            let scratch = try Scratch()
            defer { scratch.remove() }
            try makeRepo(scratch)
            try scratch.write("repo/a.txt", "changed\n")
            try scratch.git(["update-index", flag, "a.txt"])
            for source in [nil, "other"] as [String?] {
                let kept = UndoKeeper.keep(
                    request(.gitPathspecs(["a.txt"], source: source), cwd: scratch.path("repo")), in: scratch.store)
                #expect(UndoKeeper.keptWholly(kept) == false, "\(flag) \(source ?? "index"): \(kept.notes)")
            }
        }
    }

    @Test("an untracked folder where a tracked file was: the copy is not whole", arguments: [false, true])
    func untrackedFolderInAFilesPlace(isUnmerged: Bool) throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try makeRepo(scratch)
        if isUnmerged {
            // Half a merge: git makes no commit, so files are copied.
            try scratch.write("repo/Sources/x.swift", "main's own\n")
            try scratch.git(["commit", "-q", "-am", "main's own"])
            #expect(try scratch.git(["merge", "other"]).contains("CONFLICT"))
        }
        try FileManager.default.removeItem(atPath: scratch.path("repo/a.txt"))
        try scratch.write("repo/a.txt/new", "precious\n")
        for target in [UndoTarget.gitWorkingTree, .gitPathspecs(["a.txt"], source: nil), .gitPathspecs(["a.txt"], source: "other")] {
            let kept = UndoKeeper.keep(request(target, cwd: scratch.path("repo")), in: scratch.store)
            #expect(kept.notes == [UndoSkip.untrackedOverwrite("a.txt").note], "\(target)")
            #expect(UndoKeeper.keptWholly(kept) == false)
        }
        // Another file's checkout leaves the folder alone.
        if isUnmerged == false {
            let other = UndoKeeper.keep(
                request(.gitPathspecs(["Sources/x.swift"], source: nil), cwd: scratch.path("repo")), in: scratch.store)
            #expect(other.notes.isEmpty)
        }
    }
}
