#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import Testing
@testable import RVUndo

/// What a command names, as `CommandLosses.of` reads it.
private func target(_ path: String) -> FilesystemTarget {
    FilesystemTarget(apparent: path, canonical: path, scope: .unknown, kind: .unknown)
}

extension Scratch {
    /// In a config folder of its own: rv never copies out of the one its
    /// store is in.
    fileprivate var copies: UndoStore { UndoStore(root: URL(fileURLWithPath: path("config/undo"))) }

    fileprivate func makeProject() throws {
        try makePlainRepo()
        try FileManager.default.createDirectory(atPath: path("config"), withIntermediateDirectories: true)
    }

    /// Keeps what a command would lose; paths are relative to the scratch
    /// folder, a source's trailing `/` stays.
    fileprivate func keep(
        deleted: [String] = [], landings: [(String, [String])] = [], unplaced: Bool = false, cwd: String = "repo",
        now: Date = Date(), temporary: [String] = [], maxEntries: Int = UndoLimits.maxEntries,
        maxBytes: UInt64 = UndoLimits.maxBytes, budget: Duration = .seconds(10)
    ) -> UndoManifest {
        let losses = CommandLosses(
            deleted: deleted.map { target(path($0)) },
            landings: landings.map { .init(target: target(path($0.0)), sources: $0.1.map(path)) }, unplaced: unplaced)
        return UndoKeeper.keep(
            UndoRequest(
                target: .losses(losses), cwd: path(cwd), command: "x", host: "claude", reason: .allowed, budget: budget),
            in: copies, now: now, clones: false, maxBytes: maxBytes, maxEntries: maxEntries, temporary: temporary)
    }

    fileprivate func restore(_ manifest: UndoManifest, into folder: String = "repo") throws -> UndoRestoreOutcome {
        try UndoRestore.restore(manifest, from: copies, into: path(folder))
    }

    fileprivate func delete(_ relative: String) throws { try FileManager.default.removeItem(atPath: path(relative)) }

    fileprivate func names(_ relative: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path(relative)).sorted()
    }
}

@Suite("What a command rv lets run deletes or writes over")
struct UndoLossTests {
    @Test("a deleted file, folder and glob come back")
    func deletes() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for file in ["notes.txt", "a.log", "b.log", ".hidden.log", "src/x/one.py", "src/two.py", "src/two.txt"] {
            try scratch.write("repo/\(file)", "\(file)\n")
        }
        let kept = scratch.keep(deleted: ["repo/notes.txt", "repo/*.log", "repo/src/**/*.py", "repo/gone.txt"])
        #expect(kept.kind == .files)
        #expect(kept.paths == ["a.log", "b.log", "notes.txt", "src/two.py", "src/x/one.py"])
        #expect(kept.replaced == nil)
        #expect(kept.notes.isEmpty)
        for path in kept.paths { try scratch.delete("repo/\(path)") }
        #expect(try scratch.restore(kept) == .files(restored: 5, leftInPlace: []))
        #expect(scratch.read("repo/src/x/one.py") == "src/x/one.py\n")

        let folder = scratch.keep(deleted: ["repo/src"])
        #expect(folder.paths == ["src"])
        try scratch.delete("repo/src")
        #expect(try scratch.restore(folder) == .files(restored: 3, leftInPlace: []))
    }

    @Test("a file written over goes back, and the agent's version is beside it")
    func overwrite() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/notes.txt", "mine\n", mode: 0o600)
        let kept = scratch.keep(landings: [("repo/notes.txt", [])])
        #expect(kept.replaced == ["notes.txt"])
        try scratch.write("repo/notes.txt", "agent\n")
        #expect(try scratch.restore(kept) == .files(
            restored: 1, leftInPlace: [], swapped: [UndoPutBack(path: "notes.txt", beside: "notes.txt.from-agent")]))
        #expect(scratch.read("repo/notes.txt") == "mine\n")
        #expect(scratch.mode("repo/notes.txt") == 0o600)
        #expect(scratch.read("repo/notes.txt.from-agent") == "agent\n")
        // As it was already: nothing changes, and nothing is put beside it.
        #expect(try scratch.restore(kept) == .files(restored: 0, leftInPlace: []))
        #expect(try scratch.names("repo") == [".git", "notes.txt", "notes.txt.from-agent"])
        // A folder in the way is never moved.
        try scratch.delete("repo/notes.txt")
        try scratch.write("repo/notes.txt/x", "x")
        #expect(try scratch.restore(kept) == .files(restored: 0, leftInPlace: ["notes.txt"]))
    }

    @Test("a folder a command writes in, without saying where, is kept whole")
    func anyFileInFolder() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for file in ["src/a.txt", "src/deep/b.txt", "src/gone.txt", "src/node_modules/x.js"] {
            try scratch.write("repo/\(file)", "mine\n")
        }
        // `tar -xf y.tar -C src`
        let kept = scratch.keep(landings: [("repo/src", [])])
        #expect(kept.paths == ["src"])
        #expect(kept.replaced == ["src"])
        #expect(kept.tally.files == 3)
        try scratch.write("repo/src/deep/b.txt", "theirs\n")
        try scratch.write("repo/src/new.txt", "new\n")
        try scratch.delete("repo/src/gone.txt")
        #expect(try scratch.restore(kept) == .files(
            restored: 2, leftInPlace: [], swapped: [UndoPutBack(path: "src/deep/b.txt", beside: "b.txt.from-agent")]))
        #expect(scratch.read("repo/src/deep/b.txt") == "mine\n")
        #expect(scratch.read("repo/src/new.txt") == "new\n")
    }

    @Test("when any file may go, git's copy holds what no commit has, and a named file is kept too")
    func wholeProject() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try FileManager.default.createDirectory(atPath: scratch.path("config"), withIntermediateDirectories: true)
        try scratch.write("repo/untracked.txt", "u\n")
        try scratch.write("repo/a.txt", "changed\n")
        for keep in [{ scratch.keep(unplaced: true) }, { scratch.keep(deleted: ["repo"]) },
                     { scratch.keep(landings: [("repo", [])]) }, { scratch.keep(deleted: [""]) }] {
            _ = keep()
            let all = scratch.copies.list()
            #expect(Set(all.map(\.kind)) == [.git, .files])
            #expect(all.count == 2, "the same work again is the same copy")
            #expect(all.first { $0.kind == .files }?.paths == ["untracked.txt"])
            #expect(all.allSatisfy { $0.unread == true && $0.notes.isEmpty })
        }
        #expect(scratch.keep(deleted: ["repo/a.txt"], unplaced: true).paths == ["a.txt"])
        #expect(scratch.copies.list().count == 3)
    }

    @Test("with no git to ask, a project that may lose any file is copied file by file")
    func everyFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("plain/a.txt", "a\n")
        try scratch.write("plain/sub/b.txt", "b\n")
        try scratch.write("plain/.venv/x.py", "x\n")
        let kept = scratch.keep(unplaced: true, cwd: "plain")
        #expect(kept.paths == ["a.txt", "sub"])
        #expect(kept.replaced == ["a.txt", "sub"])

        try scratch.write("tree/.git", "gitdir: /elsewhere/.git/worktrees/tree\n")
        try scratch.write("tree/sub/notes.txt", "mine\n")
        let reset = UndoKeeper.keep(
            UndoRequest(target: .gitWorkingTree, cwd: scratch.path("tree/sub"), command: "git reset --hard", host: "claude",
                        reason: .unlocked, budget: .seconds(10)),
            in: scratch.copies, clones: false, temporary: [])
        #expect(reset.paths == ["sub"])
        #expect(UndoKeeper.keptWholly(reset))
    }

    @Test("in the middle of a merge, and before the first commit, a reset's copy is of the files")
    func noCommitToMake() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try scratch.write("repo/same.txt", "same\n")
        try scratch.git(["add", "same.txt"])
        try scratch.git(["commit", "-q", "-m", "second"])
        try scratch.git(["checkout", "-q", "-b", "other"])
        try scratch.write("repo/a.txt", "theirs\n")
        try scratch.git(["commit", "-q", "-a", "-m", "theirs"])
        try scratch.git(["checkout", "-q", "main"])
        try scratch.write("repo/a.txt", "ours\n")
        try scratch.git(["commit", "-q", "-a", "-m", "ours"])
        _ = try? scratch.git(["merge", "-q", "other"])
        try scratch.write("repo/a.txt", "half resolved\n")
        try scratch.write("repo/staged.txt", "staged\n")
        try scratch.git(["add", "staged.txt"])

        // `git merge --abort`
        let kept = UndoKeeper.keep(request(.gitWorkingTree, cwd: scratch.path("repo")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(kept))
        #expect(kept.kind == .files)
        #expect(kept.paths == ["a.txt", "staged.txt"])
        try scratch.git(["merge", "--abort"])
        #expect(scratch.read("repo/a.txt") == "ours\n")
        #expect(try UndoRestore.restore(kept, from: scratch.store, into: scratch.path("repo")) == .files(
            restored: 2, leftInPlace: [], swapped: [UndoPutBack(path: "a.txt", beside: "a.txt.from-agent")]))
        #expect(scratch.read("repo/a.txt") == "half resolved\n")
        #expect(scratch.read("repo/staged.txt") == "staged\n")

        try FileManager.default.createDirectory(atPath: scratch.path("new"), withIntermediateDirectories: true)
        try scratch.git(["init", "-q", "-b", "main"], in: "new")
        try scratch.write("new/first.txt", "first\n")
        try scratch.git(["add", "first.txt"], in: "new")
        let first = UndoKeeper.keep(request(.gitWorkingTree, cwd: scratch.path("new")), in: scratch.store)
        #expect(UndoKeeper.keptWholly(first))
        #expect(first.paths == ["first.txt"])
    }

    @Test("a project with too many files to look through is git's to copy")
    func tooManyNames() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try FileManager.default.createDirectory(atPath: scratch.path("config"), withIntermediateDirectories: true)
        for number in 0..<30 { try scratch.write("repo/many/\(number).txt", "x\n") }
        try scratch.write("repo/a.txt", "changed\n")
        let kept = scratch.keep(deleted: ["repo/**/*.log"], maxEntries: 20)
        #expect(kept.kind == .skipped, "untracked files are past the limit too")
        #expect(scratch.copies.list().contains { $0.kind == .git })
    }

    @Test("too many files outside the project: the copy says so")
    func tooManyOutside() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeRepo()
        try FileManager.default.createDirectory(atPath: scratch.path("config"), withIntermediateDirectories: true)
        try scratch.write("repo/a.txt", "changed\n")
        for number in 0..<30 {
            try scratch.write("src/\(number).txt", "new\n")
            try scratch.write("big/\(number).txt", "old\n")
        }
        let note = UndoSkip.tooManyFiles(count: 20).note
        let kept = scratch.keep(landings: [("big", ["src/*"])], maxEntries: 20)
        #expect(kept.notes == [note])
        #expect(scratch.copies.list().contains { $0.kind == .git }, "the project's own change is kept")
        // Inside the project git has them all.
        for number in 0..<30 { try scratch.write("repo/many/\(number).txt", "x\n") }
        try scratch.git(["add", "-A"])
        try scratch.git(["commit", "-q", "-m", "many"])
        try scratch.write("repo/a.txt", "again\n")
        #expect(scratch.keep(deleted: ["repo/many/*"], maxEntries: 20).notes.isEmpty)
    }

    @Test("a new file, an empty one or nothing at all writes no copy")
    func nothingLost() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/empty.txt", "")
        let kept = scratch.keep(
            deleted: ["repo/gone", "repo/*.log"],
            landings: [("repo/new.txt", []), ("repo/empty.txt", []), ("repo/docs", ["repo/a.txt"])])
        #expect(kept.kind == .skipped)
        #expect(UndoKeeper.keptWholly(kept))
        #expect(FileManager.default.fileExists(atPath: scratch.copies.root.path) == false)
    }

    @Test("a folder loses what each source has another version of")
    func intoFolder() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for file in ["src/a.txt", "src/deep/b.txt", "src/new.txt", "c.txt"] { try scratch.write("repo/\(file)", "newer\n") }
        for file in ["docs/a.txt", "docs/deep/b.txt", "docs/only.txt", "docs/c.txt", "docs/src/a.txt"] {
            try scratch.write("repo/\(file)", "old\n")
        }
        // The same size and time as its source: a copy would change nothing.
        try scratch.write("repo/src/same.txt", "same\n")
        try scratch.write("repo/docs/same.txt", "same\n")
        let when = [FileAttributeKey.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)]
        for folder in ["src", "docs"] {
            try FileManager.default.setAttributes(when, ofItemAtPath: scratch.path("repo/\(folder)/same.txt"))
        }
        // `cp -r src/ c.txt docs`: `src`'s contents, or `src` itself.
        let kept = scratch.keep(landings: [("repo/docs", ["repo/src/", "repo/c.txt"])])
        #expect(kept.paths == ["docs/a.txt", "docs/c.txt", "docs/deep/b.txt", "docs/src/a.txt"])
        #expect(kept.replaced?.sorted() == kept.paths)
    }

    @Test("a mirrored folder gets back what it lost, and keeps what is new")
    func mirror() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/from/both.txt", "theirs, longer\n")
        try scratch.write("repo/to/both.txt", "mine\n")
        try scratch.write("repo/to/only.txt", "only mine\n")
        try scratch.write("repo/to/same.txt", "same\n")
        // `rsync -a --delete from/ to/`
        let kept = scratch.keep(deleted: ["repo/to"], landings: [("repo/to", ["repo/from/"])])
        #expect(kept.paths == ["to"])
        #expect(kept.replaced == ["to/both.txt"])
        try scratch.write("repo/to/both.txt", "theirs, longer\n")
        try scratch.delete("repo/to/only.txt")
        try scratch.write("repo/to/same.txt", "edited since\n")
        #expect(try scratch.restore(kept) == .files(
            restored: 2, leftInPlace: ["to/same.txt"],
            swapped: [UndoPutBack(path: "to/both.txt", beside: "both.txt.from-agent")]))
        #expect(scratch.read("repo/to/both.txt") == "mine\n")
        #expect(scratch.read("repo/to/only.txt") == "only mine\n")
        #expect(scratch.read("repo/to/same.txt") == "edited since\n")
    }

    @Test("a link is kept, and so is the file a write through it reaches")
    func links() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/real/notes.txt", "mine\n")
        symlink("real/notes.txt", scratch.path("repo/notes.txt"))
        let kept = scratch.keep(landings: [("repo/notes.txt", [])])
        #expect(kept.paths == ["notes.txt", "real/notes.txt"])
        // `ln -sf /dev/null notes.txt` replaced the link.
        try scratch.delete("repo/notes.txt")
        symlink("/dev/null", scratch.path("repo/notes.txt"))
        #expect(try scratch.restore(kept) == .files(
            restored: 0, leftInPlace: [], swapped: [UndoPutBack(path: "notes.txt", beside: "notes.txt.from-agent")]))
        #expect(scratch.read("repo/notes.txt") == "mine\n")
        #expect(scratch.isLink("repo/notes.txt.from-agent"))
    }

    @Test("files outside the project are kept apart; temporary ones are not")
    func outside() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/a.txt", "a\n")
        try scratch.write("Documents/tax.pdf", "tax\n")
        try scratch.write("Documents/old/x.txt", "x\n")
        try scratch.write("passing/out.txt", "out\n")
        let kept = scratch.keep(
            deleted: ["repo/a.txt", "Documents/old"], landings: [("Documents/tax.pdf", []), ("passing/out.txt", [])],
            temporary: [scratch.path("passing")])
        #expect(kept.paths == ["a.txt"])
        let all = scratch.copies.list()
        #expect(all.count == 2)
        let outside = try #require(all.first { $0.kind == .outside })
        #expect(outside.paths == [scratch.path("Documents/tax.pdf")])
        #expect(outside.isOffered(repository: scratch.path("repo"), cwd: scratch.path("repo")))
        #expect(kept.notes == [UndoSkip.outsideRepository(scratch.path("Documents/old")).note])
    }

    @Test("a glob through a linked folder names what the shell finds there")
    func globThroughALink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("src/f.txt", "new\n")
        try scratch.write("Documents/f.txt", "old\n")
        try FileManager.default.createSymbolicLink(atPath: scratch.path("link"), withDestinationPath: scratch.path("src"))
        let kept = scratch.keep(landings: [("Documents", ["link/*"])])
        #expect(kept.kind == .outside)
        #expect(kept.paths == [scratch.path("Documents/f.txt")])
    }

    @Test("a folder git does not track, and a worktree, keep their files too")
    func anyFolder() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("plain/sub/notes.txt", "mine\n")
        let kept = scratch.keep(deleted: ["plain/sub"], cwd: "plain")
        #expect(kept.repoRoot == scratch.path("plain"))
        #expect(kept.isOffered(repository: nil, cwd: scratch.path("plain")))
        #expect(kept.isOffered(repository: nil, cwd: scratch.root) == false)
        try scratch.delete("plain/sub")
        #expect(try scratch.restore(kept, into: "plain") == .files(restored: 1, leftInPlace: []))

        try scratch.write("tree/.git", "gitdir: /elsewhere/.git/worktrees/tree\n")
        try scratch.write("tree/sub/notes.txt", "mine\n")
        let worktree = scratch.keep(deleted: ["tree/sub/notes.txt"], cwd: "tree/sub")
        #expect(worktree.repoRoot == scratch.path("tree"))
        #expect(worktree.paths == ["sub/notes.txt"])
        #expect(UndoKeeper.project(from: scratch.path("tree/sub")) == scratch.path("tree"))
        #expect(worktree.isOffered(repository: scratch.path("tree"), cwd: scratch.path("tree")))
    }

    @Test("folders a tool fills again are left out, wherever they are")
    func rebuilt() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for file in ["node_modules/x/index.js", "web/node_modules/y.js", "web/app.js", "target/debug/a.o", "target/CACHEDIR.TAG",
                     "maps/target/keep.txt"] {
            try scratch.write("repo/\(file)", "x\n")
        }
        #expect(scratch.keep(deleted: ["repo/node_modules", "repo/target/debug"]).notes == [UndoOutside.nothingReplacedNote])
        let kept = scratch.keep(deleted: ["repo/web", "repo/maps"])
        #expect(kept.tally.files == 2)
        let data = String(scratch.copies.dataDirectory(of: kept).path.dropFirst(scratch.root.count + 1))
        #expect(try scratch.names(data + "/web") == ["app.js"])
        #expect(try scratch.names(data + "/maps/target") == ["keep.txt"])
    }

    @Test("a secrets file and git's own files are never copied")
    func neverCopied() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/.git/hooks/pre-commit", "x\n")
        try scratch.write("repo/app/.env", "KEY=1\n")
        try scratch.write("repo/app/main.py", "x\n")
        let kept = scratch.keep(deleted: ["repo/app", "repo/.git/hooks"], landings: [("repo/app/.env", [])])
        #expect(kept.paths == ["app"])
        #expect(kept.notes == ["Not copied: app/.env is a secrets file."])
    }

    @Test("too many files, or no time, leaves a note and no half copy")
    func bounded() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for number in 0..<30 { try scratch.write("repo/src/\(number).txt", "x\n") }
        for maxEntries in [10, 25] {
            let many = scratch.keep(deleted: ["repo/src", "repo/src/*.txt"], maxEntries: maxEntries)
            #expect(many.kind == .skipped)
            #expect(many.notes == [UndoSkip.tooManyFiles(count: maxEntries).note])
        }
        let late = scratch.keep(deleted: ["repo/src"], budget: .zero)
        #expect(late.kind == .skipped)
        #expect(late.notes == [UndoSkip.outOfTime.note])
        #expect(scratch.copies.list().allSatisfy { $0.paths.isEmpty })
    }

    @Test("a file too big for the copy costs only itself")
    func keepsWhatFits() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        for place in ["repo", "Documents"] {
            try scratch.write("\(place)/big.bin", String(repeating: "x", count: 4096))
            try scratch.write("\(place)/notes.txt", "mine\n")
        }
        for number in 0..<30 { try scratch.write("repo/many/\(number).txt", "x\n") }

        let kept = scratch.keep(deleted: ["repo/big.bin", "repo/many", "repo/notes.txt"], maxEntries: 20, maxBytes: 1024)
        #expect(kept.kind == .files)
        #expect(kept.paths == ["notes.txt"])
        #expect(kept.notes == [
            UndoSkip.tooBig(bytes: 4096).leavingOut("big.bin"), UndoSkip.tooManyFiles(count: 20).leavingOut("many"),
        ])
        // Nothing that needs the whole way back may run on it.
        #expect(UndoKeeper.keptWholly(kept) == false)

        let outside = scratch.keep(deleted: ["Documents/big.bin", "Documents/notes.txt"], maxBytes: 1024)
        #expect(outside.kind == .outside)
        #expect(outside.paths.map { ($0 as NSString).lastPathComponent } == ["notes.txt"])
        #expect(outside.notes.count == 1)

        let alone = scratch.keep(deleted: ["repo/big.bin"], maxBytes: 1024)
        #expect(alone.kind == .skipped)
        #expect(alone.notes == [UndoSkip.tooBig(bytes: 4096).note])
    }

    @Test("a command that stops for want of a whole copy leaves none, and the one before it stays")
    func undecided() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/notes.txt", "mine\n")
        try scratch.write("repo/.env", "KEY=1\n")
        func request(_ files: [String]) -> UndoRequest {
            UndoRequest(
                target: .paths(files.map { UndoPath(path: scratch.path("repo/" + $0)) }), cwd: scratch.path("repo"),
                command: "python3 -c …", host: "claude", reason: .watched, budget: .seconds(30))
        }
        #expect(UndoKeeper.keepWholly([request(["notes.txt"])], in: scratch.copies))
        let first = scratch.copies.list().map(\.id)
        #expect(first.count == 1)
        #expect(UndoKeeper.keepWholly([request(["notes.txt"]), request([".env"])], in: scratch.copies) == false)
        #expect(scratch.copies.list().map(\.id) == first)
        #expect(try scratch.names("config/undo").count == 1)
    }

    @Test("the same loss twice is one copy")
    func same() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/notes.txt", "mine\n")
        try scratch.write("Documents/x.txt", "x\n")
        let first = scratch.keep(deleted: ["repo/notes.txt"], landings: [("Documents/x.txt", [])])
        let second = scratch.keep(deleted: ["repo/notes.txt"], landings: [("Documents/x.txt", [])])
        let all = scratch.copies.list()
        #expect(all.count == 2)
        #expect(all.contains { $0.id == second.id } && all.contains { $0.id == first.id } == false)
        try scratch.write("repo/notes.txt", "more\n")
        _ = scratch.keep(deleted: ["repo/notes.txt"])
        #expect(scratch.copies.list().count == 3)
    }

    @Test("a record that points out of the project is refused", arguments: ["../x", ".git/hooks/x", "/etc/x"])
    func tampered(path: String) throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/notes.txt", "mine\n")
        var kept = scratch.keep(landings: [("repo/notes.txt", [])])
        kept.replaced = [path]
        #expect(throws: UndoRestoreRefusal.notOurs) { try scratch.restore(kept) }
    }
}

@Suite("Copies before a command rv allows are counted apart")
struct UndoAllowedShelfTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// A copy of `path` made `minutesAgo`.
    private func copy(_ path: String, _ minutesAgo: Int, _ reason: UndoReason = .allowed) -> UndoManifest {
        var tally = UndoTally()
        tally.bytes = 10
        return UndoManifest(
            schema: UndoManifest.schema, id: "\(path)-\(minutesAgo)", createdAt: Self.now.addingTimeInterval(-60 * Double(minutesAgo)),
            host: "claude", command: "x", reason: reason, repoRoot: "/r", kind: .files, git: nil, paths: [path],
            tally: tally, notes: [])
    }

    @Test("they never push out a copy made before a stop, and a quarter goes at a time")
    func apart() {
        let stops = (0..<50).map { copy("stop\($0)", 10_000 - $0, .watched) }
        let most = UndoLimits.allowedMaxCopies
        #expect(UndoStore.evictions(stops + (1...most).map { copy("f\($0)", $0) }, now: Self.now).isEmpty)
        let going = UndoStore.evictions(stops + (1...(most + 1)).map { copy("f\($0)", $0) }, now: Self.now)
        #expect(going.count == most / 4 + 1)
        #expect(going.first?.paths == ["f\(most + 1)"])
        #expect(going.allSatisfy { $0.reason == .allowed })
    }

    @Test("of a file kept again and again, the first and the last copy stay longest")
    func betweenTwo() {
        let most = UndoLimits.allowedMaxCopies
        let log = (1...60).map { copy("build.log", $0) }
        let others = (1...(most - 59)).map { copy("f\($0)", 100 + $0) }
        let going = UndoStore.evictions(log + others, now: Self.now).map(\.id)
        #expect(going.count == most / 4 + 1)
        #expect(going.allSatisfy { $0.hasPrefix("build.log") })
        #expect(going.contains("build.log-1") == false && going.contains("build.log-60") == false)
    }

    @Test("one made in the last minute stays: its command may not have run yet")
    func grace() {
        let fresh = (0...UndoLimits.allowedMaxCopies).map { copy("f\($0)", 0) }
        #expect(UndoStore.evictions(fresh, now: Self.now).isEmpty)
    }

    @Test("a small copy prunes only a store that is over or holds one past its time")
    func prunesSeldom() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeProject()
        try scratch.write("repo/notes.txt", "mine\n")
        let kept = scratch.keep(deleted: ["repo/notes.txt"])
        #expect(scratch.copies.needsPruning(after: kept, now: Date()) == false)
        #expect(scratch.copies.needsPruning(after: kept, now: Date(timeIntervalSinceNow: UndoLimits.retention + 60)))
        var big = kept
        big.tally.bytes = UndoStore.smallCopy
        #expect(scratch.copies.needsPruning(after: big, now: Date()))
        var stop = kept
        stop.reason = .watched
        #expect(scratch.copies.needsPruning(after: stop, now: Date()))
    }
}
