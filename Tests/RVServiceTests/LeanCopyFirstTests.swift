import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVUndo
import Testing
@testable import RVService

/// Lean cuts that lose no work: a checkout of named files once rv has kept
/// a copy, a push with its output plumbed, temp cleanup after a `cd`, and a
/// move inside the home folder.
@Suite("Lean stop list: copy first", .timeLimit(.minutes(4)))
struct LeanCopyFirstTests {
    typealias Place = LeanStopsTests.Place

    /// The repository with an unsaved change to `README.md`, and `feature`
    /// one commit ahead with its own `README.md` and `Sources/x.swift`.
    static func place() throws -> Place {
        let place = try LeanStopsTests.place()
        let repo = place.repo
        try GitFixture.git(["checkout", "-q", "feature"], in: repo)
        try "feature readme".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "feature x".write(to: repo.appendingPathComponent("Sources/x.swift"), atomically: true, encoding: .utf8)
        try GitFixture.git(["add", "README.md", "Sources"], in: repo)
        try GitFixture.git(
            ["-c", "user.name=rv", "-c", "user.email=rv@example.invalid", "commit", "-q", "-m", "two"], in: repo)
        try GitFixture.git(["checkout", "-q", "main"], in: repo)
        try "unsaved work".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        return place
    }

    static func apply(
        _ command: String, place: Place, cwd: WorkingDirectory? = nil, host: LedgerHost = .hook(.claude)
    ) async -> EvaluationResult {
        await GatedEvaluate().apply(
            command: ShellCommand(rawValue: command), cwd: cwd ?? place.cwd, home: place.lean,
            grants: EphemeralAllowOnceTable(), now: Date(), allowlist: { .empty }, host: host)
    }

    static func store(_ place: Place) -> UndoStore {
        UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: place.lean))
    }

    static func readme(_ place: Place) -> String? {
        try? String(contentsOf: place.repo.appendingPathComponent("README.md"), encoding: .utf8)
    }

    @Test(
        "cut: a checkout or restore of named files runs once its copy is kept, and rv undo puts the work back",
        arguments: [
            "git checkout -- README.md",
            "git checkout -- README.md 2>/dev/null",
            "git restore README.md",
            "git checkout feature -- README.md",
            "git checkout -q feature -- README.md Sources",
            "git status --short && git checkout -- README.md && git log --oneline -1",
            "git checkout -- README.md; git fetch -q 2>&1 | tail -1",
        ]
    )
    func copyFirstRoundTrip(command: String) async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let result = await Self.apply(command, place: place)
        #expect(result.decision == .allow, "\(command): \(result.decision)")
        let kept = Self.store(place).list()
        #expect(kept.count == 1, "\(command): one copy, kept first")
        let manifest = try #require(kept.first)
        #expect(manifest.kind == .git && manifest.reason == .watched)

        // The command runs and throws the change away; rv undo brings it back.
        let words = command.contains("feature") ? ["checkout", "feature", "--", "README.md"] : ["checkout", "--", "README.md"]
        try GitFixture.git(words, in: place.repo)
        #expect(Self.readme(place) != "unsaved work")
        try GitFixture.git(["reset", "-q", "--hard"], in: place.repo)
        _ = try UndoRestore.restore(manifest, from: Self.store(place), into: place.repo.path)
        #expect(Self.readme(place) == "unsaved work")
    }

    @Test("cut: after a cd into the repository, the copy is kept there")
    func copyFirstAfterCd() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let elsewhere = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-lean-plain-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: elsewhere) }
        let cwd = try #require(WorkingDirectory(validating: elsewhere.path))
        for command in [
            "cd \(place.repo.path) && git checkout -- README.md 2>/dev/null && git status -sb",
            // A `;` may leave the shell where it started: no repository there.
            "cd \(place.repo.path); git checkout -- README.md; git log --oneline -1",
        ] {
            let result = await Self.apply(command, place: place, cwd: cwd)
            #expect(result.decision == .allow, "\(command): \(result.decision)")
        }
        let roots = Self.store(place).list().map { UndoKeeper.realPath($0.repoRoot) }
        #expect(roots.count == 2 && roots.allSatisfy { $0 == UndoKeeper.realPath(place.repo.path) })
    }

    @Test("kept: no whole copy, no run")
    func noCopyStops() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        // Not an agent's hook: rv keeps no copy, so it stops.
        let tty = await Self.apply("git checkout -- README.md", place: place, host: .tty)
        #expect(tty.decision != .allow)
        // An untracked file `feature` would overwrite: the copy keeps tracked files only.
        try FileManager.default.createDirectory(
            at: place.repo.appendingPathComponent("Sources"), withIntermediateDirectories: true)
        try "agent's new file".write(
            to: place.repo.appendingPathComponent("Sources/x.swift"), atomically: true, encoding: .utf8)
        let untracked = await Self.apply("git checkout feature -- Sources", place: place)
        #expect(untracked.decision != .allow)
        // A worktree (`.git` is a file): rv will not run git there.
        let worktree = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-lean-wt-\(UUID().uuidString)", isDirectory: true)
        try GitFixture.git(["worktree", "add", "-q", worktree.path, "feature"], in: place.repo)
        defer { try? FileManager.default.removeItem(at: worktree) }
        try "unsaved".write(to: worktree.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        let inWorktree = await Self.apply(
            "git checkout -- README.md", place: place, cwd: try #require(WorkingDirectory(validating: worktree.path)))
        #expect(inWorktree.decision != .allow)
        #expect(Self.store(place).list().allSatisfy { $0.kind != .git || $0.repoRoot != worktree.path })
    }

    @Test(
        "kept: the whole tree, the root, globs, magic and every pinned discard stop under lean",
        arguments: [
            "git checkout -- .",
            "git checkout -- ./",
            "git checkout -- :/",
            "git checkout -- '*.md'",
            "git checkout -- Sources/..",
            "git checkout -- ..",
            "git checkout --pathspec-from-file=list.txt",
            "git checkout -p -- README.md",
            "git -C . checkout -- README.md",
            "GIT_DIR=.git git checkout -- README.md",
            "git checkout -- $FILE",
            "git checkout -- README.md > ~/.bashrc",
            "git restore .",
            "git checkout -- . 2>/dev/null",
            "git reset --hard",
            "git clean -fd",
            "git stash clear",
            "git checkout -- README.md && git reset --hard",
        ]
    )
    func pinnedStops(command: String) async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await Self.apply(command, place: place)
        #expect(lean.decision != .allow, "\(command) must stop under lean")
        #expect(Self.readme(place) == "unsaved work")
    }

    @Test("a peek says the cut; the full list still stops it")
    func peekAndFull() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await LeanStopsTests.verdict("git checkout -- README.md", home: place.lean, cwd: place.cwd)
        #expect(lean.result.decision == .allow)
        if case .deny = lean.wouldBe?.result.decision {} else { Issue.record("lean logs the would-be stop") }
        #expect(Self.store(place).list().isEmpty, "a peek keeps nothing")
        let full = await LeanStopsTests.verdict("git checkout -- README.md", home: place.full, cwd: place.cwd)
        #expect(full.result.decision != .allow)
    }

    /// `git checkout --detach <rev>` without `-f` refuses to overwrite a
    /// local change (git: "Your local changes … would be overwritten").
    /// It is a branch switch, never a discard, with or without its output
    /// plumbed.
    @Test("a detached checkout loses no work: git refuses, and rv lets it run")
    func detachedCheckout() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        for command in ["git checkout --detach feature 2>&1 | tail -1", "git checkout --detach feature"] {
            for home in [place.lean, place.full] {
                let verdict = await LeanStopsTests.verdict(command, home: home, cwd: place.cwd)
                #expect(verdict.result.decision == .allow, "\(command): \(verdict.result.decision)")
            }
        }
        #expect(throws: (any Error).self) { try GitFixture.git(["checkout", "-q", "--detach", "feature"], in: place.repo) }
        #expect(Self.readme(place) == "unsaved work")
        let forced = await LeanStopsTests.verdict("git checkout -f --detach feature", home: place.lean, cwd: place.cwd)
        #expect(forced.result.decision != .allow)
    }

    @Test(
        "a push with its output plumbed reads as the push",
        arguments: [
            ("git push -u origin feature 2>&1 | tail -3", true),
            ("git push origin feature 2>&1 | tail -1", true),
            ("git push -u origin feature 2>&1 | head -5", true),
            ("cd . && git push -u origin feature 2>&1 | tail -3", true),
            ("git push --force origin feature 2>&1 | tail -3", false),
            ("git push -f origin feature 2>&1 | tail -1", false),
            ("git push origin +feature 2>&1 | tail -1", false),
            ("git push --mirror origin 2>&1 | tail -1", false),
            ("git push origin feature 2>&1 | tail -1; git stash clear", false),
        ]
    )
    func pushPlumbing(command: String, runs: Bool) async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
        #expect((lean.result.decision == .allow) == runs, "\(command): \(lean.result.decision)")
        let full = await LeanStopsTests.verdict(command, home: place.full, cwd: place.cwd)
        #expect(full.result.decision != .allow, "\(command): the full list stops it")
    }

    @Test("temp cleanup after a cd into a temp folder runs; a cd anywhere else keeps the stop")
    func tempCleanupAfterCd() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let scratch = URL(fileURLWithPath: "/tmp/rv-lean-scratch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: scratch.appendingPathComponent("build/old"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: scratch.appendingPathComponent("clone/.git"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let dir = scratch.path
        let runs = [
            "cd \(dir) && rm -rf build && mkdir -p build/mnt",
            "cd \(dir) && rm -rf build && mkdir build && echo hi > build/x",
            "mkdir -p \(dir)/b && cd \(dir)/b && rm -rf old && mkdir old",
            "cd \(dir) && rm -rf build/old missing",
        ]
        for command in runs {
            let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
            #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
            let full = await LeanStopsTests.verdict(command, home: place.full, cwd: place.cwd)
            #expect(full.result.decision != .allow, "\(command): the full list stops it")
        }
        let stops = [
            "cd ~ && rm -rf x",
            "cd / && rm -rf tmp/x",
            "cd /tmp && rm -rf /",
            "cd /tmp && rm -rf x",
            "cd \(dir) && rm -rf .",
            "cd \(dir) && rm -rf ..",
            "cd \(dir) && rm -rf \(dir)",
            "cd \(dir) && rm -rf *",
            "cd \(dir) && rm -rf $X",
            "cd \(dir) && rm -rf clone",
            "cd \(dir) && rm -rf build && rm -rf ~",
            "cd \(dir) && cd ~ && rm -rf build",
            "cd \(dir); rm -rf src",
            "cd \(dir) || rm -rf src",
            "(cd \(dir)) && rm -rf src",
            "cd \(dir) && rm -rf build && git reset --hard",
        ]
        for command in stops {
            let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
            #expect(lean.result.decision != .allow, "\(command) must stop under lean")
        }
    }

    @Test("a move inside the home folder that deletes nothing runs; the rest keeps the stop")
    func moveWithinHome() async throws {
        let place = try Self.place()
        defer { LeanStopsTests.remove(place) }
        let proj = URL(fileURLWithPath: place.lean.rawValue).appendingPathComponent("proj/a", isDirectory: true)
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        for command in [
            "mv ~/proj/a ~/proj/set-aside",
            "mv ~/proj/a ~/proj/old/a && git status",
        ] {
            let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
            #expect(lean.result.decision == .allow, "\(command): \(lean.result.decision)")
        }
        for command in [
            "mv ~/proj ~/elsewhere",
            "mv ~ /tmp/x",
            "mv ~/proj/a /tmp/rv-lean-gone && rm -rf /tmp/rv-lean-gone",
            "mv ~/proj/a ~/proj/b && rm -rf ~/proj/b",
            "mv ~/proj/a ./build && rm -rf build",
            "mv ~/.ssh/id_rsa ~/proj/key",
            "mv ~/proj/a /etc/x",
            "mv $HOME/proj/a ~/proj/b",
        ] {
            let lean = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
            #expect(lean.result.decision != .allow, "\(command) must stop under lean")
        }
    }
}
