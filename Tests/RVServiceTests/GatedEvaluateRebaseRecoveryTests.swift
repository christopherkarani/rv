import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVUndo
import Testing
@testable import RVService

/// In the middle of a rebase `git checkout -- file` is how git itself says
/// to go on, so its stop lets go: only for a rebase git really has under
/// way, and only once rv has a copy of the work it throws away.
@Suite("GatedEvaluate rebase recovery", .copyBudget(.seconds(30)), .timeLimit(.minutes(4)))
struct GatedEvaluateRebaseRecoveryTests {
    typealias Place = LeanStopsTests.Place

    @Test("a discard git is waiting for runs, and `rv undo` gives the unsaved work back", arguments: Stopped.allCases)
    func discardRunsAfterACopy(_ stopped: Stopped) async throws {
        let place = try stopped.place()
        defer { LeanStopsTests.remove(place) }
        let result = await apply("git checkout -- notes.txt", place)
        #expect(result.decision == .allow)
        #expect(result.analysis.gitAction == .discardWorktree(pathspecs: ["notes.txt"], source: nil))

        let store = store(place)
        let kept = try #require(store.list().first)
        #expect(kept.reason == .allowed)
        #expect(kept.notes == [])
        try GitFixture.git(["checkout", "--", "notes.txt"], in: place.repo)
        #expect(try read("notes.txt", place) == "saved notes\n")
        _ = try UndoRestore.restore(kept, from: store, into: kept.repoRoot)
        #expect(try read("notes.txt", place) == "unsaved notes\n")
    }

    @Test("a worktree's rebase counts too, whichever way its .git file names the folder", arguments: [false, true])
    func discardInAWorktree(isRelative: Bool) async throws {
        let place = try Stopped.rebase.place(inWorktree: true)
        defer { LeanStopsTests.remove(place) }
        if isRelative {
            let link = place.repo.appendingPathComponent(".git")
            let folder = try String(contentsOf: link, encoding: .utf8).dropFirst("gitdir: ".count)
            let shared = place.repo.deletingLastPathComponent().path
            #expect(folder.contains(shared + "/"))
            try "gitdir: ../\(folder.components(separatedBy: shared + "/")[1])".write(to: link, atomically: true, encoding: .utf8)
        }
        #expect(await apply("git checkout -- notes.txt", place).decision == .allow)
        let kept = try #require(store(place).list().first)
        #expect(kept.paths.contains("notes.txt"))
    }

    @Test("other spellings of the same discard", arguments: [
        "git restore .", "git checkout --theirs -- README.md", "bash -c 'git checkout -- notes.txt'",
    ])
    func otherSpellings(_ command: String) async throws {
        let place = try Stopped.rebase.place()
        defer { LeanStopsTests.remove(place) }
        #expect(await apply(command, place).decision == .allow)
        #expect(store(place).list().isEmpty == false)
    }

    @Test("everything else stays a stop during a rebase", arguments: [
        ("git reset --hard", "core.git:reset-hard"), ("git checkout -- notes.txt; git reset --hard", nil),
        ("bash -c git checkout -- notes.txt", nil),
        ("git checkout -- notes.txt > ~/.zshrc", nil), ("git checkout -- notes.txt 2> ~/.bashrc", nil),
        ("git restore . > /etc/passwd", nil), ("git checkout -- notes.txt > .mcp.json", nil),
        ("bash -c 'git checkout -- notes.txt > ~/.zshrc'", nil), ("bash -c 'git checkout -- notes.txt' > ~/.zshrc", nil),
        ("GIT_WORK_TREE=/tmp git checkout -- notes.txt", nil), ("git checkout -- notes.txt\necho x > ~/.zshrc", nil),
    ])
    func othersStayStopped(_ command: String, _ rule: String?) async throws {
        let place = try Stopped.rebase.place()
        defer { LeanStopsTests.remove(place) }
        guard case .deny(let deny) = await apply(command, place).decision else {
            Issue.record("must stay a stop")
            return
        }
        if let rule { #expect(deny.ruleID.rawValue == rule) }
        #expect(store(place).list().isEmpty)
    }

    @Test("a folder that only has a rebase's name proves nothing", arguments: [
        [:], ["rebase-merge/": ""], ["rebase-apply/": ""], ["rebase-merge/orig-head": "x\n", "rebase-merge/onto": "x\n"],
        ["rebase-merge/orig-head": String(repeating: "a", count: 40) + "\n"], ["rebase-apply/applying": "\n"],
    ])
    func plantedFolder(_ files: [String: String]) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        for (name, text) in files {
            let file = place.repo.appendingPathComponent(".git/" + name)
            let folder = name.hasSuffix("/") ? file : file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if name.hasSuffix("/") == false { try text.write(to: file, atomically: true, encoding: .utf8) }
        }
        guard case .deny(let deny) = await apply("git checkout -- README.md", place).decision else {
            Issue.record("must stay a stop")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:checkout-discard")
    }

    @Test("with no way to keep the copy, the discard stays a stop")
    func noCopyNoException() async throws {
        let place = try Stopped.rebase.place()
        defer { LeanStopsTests.remove(place) }
        // No agent's hook call, so no copy.
        let atTerminal = await apply("git checkout -- notes.txt", place, host: .tty)
        #expect(atTerminal.decision != .allow)
        // The unsaved work is a secret, which rv never copies.
        try "KEY=1\n".write(to: place.repo.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try GitFixture.git(["add", "-f", ".env"], in: place.repo)
        #expect(await apply("git checkout -- .", place).decision != .allow)
    }

    @Test("without a folder there is no rebase to look for")
    func noFolder() async throws {
        let place = try Stopped.rebase.place()
        defer { LeanStopsTests.remove(place) }
        let result = await GatedEvaluate().apply(
            command: ShellCommand(rawValue: "git checkout -- notes.txt"), cwd: nil, home: place.full,
            grants: EphemeralAllowOnceTable(), now: LeanStopsTests.now, allowlist: { .empty }, host: .hook(.claude))
        guard case .deny(let deny) = result.decision else {
            Issue.record("must stay a stop")
            return
        }
        #expect(deny.ruleID.rawValue == "core.git:checkout-discard")
    }

    // MARK: Fixtures

    private func apply(_ command: String, _ place: Place, host: LedgerHost = .hook(.claude)) async -> EvaluationResult {
        // The full stop list: the lean one lets a discard run by itself.
        await GatedEvaluate().apply(
            command: ShellCommand(rawValue: command), cwd: place.cwd, home: place.full,
            grants: EphemeralAllowOnceTable(), now: LeanStopsTests.now, allowlist: { .empty }, host: host)
    }

    private func store(_ place: Place) -> UndoStore {
        UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: place.full))
    }

    private func read(_ name: String, _ place: Place) throws -> String {
        try String(contentsOf: place.repo.appendingPathComponent(name), encoding: .utf8)
    }
}

/// What git has stopped in the middle of, on a conflict in README.md.
enum Stopped: CaseIterable {
    case rebase
    case rebaseWithPatches
    case am

    /// A repository, or a worktree of one, in that state, with unsaved work
    /// in notes.txt, which git tracks.
    func place(inWorktree: Bool = false) throws -> LeanStopsTests.Place {
        var place = try LeanStopsTests.place()
        func git(_ arguments: String...) throws {
            try GitFixture.git(["-c", "user.name=rv", "-c", "user.email=rv@example.invalid"] + arguments, in: place.repo)
        }
        func write(_ name: String, _ text: String) throws {
            try text.write(to: place.repo.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        try write("README.md", "main's\n")
        try write("notes.txt", "saved notes\n")
        try git("add", "-A")
        try git("commit", "-q", "-m", "main's")
        if inWorktree {
            let folder = place.repo.deletingLastPathComponent().appendingPathComponent("rv-worktree-\(UUID().uuidString)")
            try git("worktree", "add", "-q", folder.path, "feature")
            place = LeanStopsTests.Place(
                lean: place.lean, full: place.full, cwd: try #require(WorkingDirectory(validating: folder.path)), repo: folder)
        } else {
            try git("switch", "-q", "feature")
        }
        try write("README.md", "feature's\n")
        try git("commit", "-q", "-am", "feature's")
        #expect(throws: GitFixture.GitFixtureError.self, "it stops on the conflict") {
            switch self {
            case .rebase: try git("rebase", "-q", "main")
            case .rebaseWithPatches: try git("rebase", "-q", "--apply", "main")
            case .am:
                try git("format-patch", "-q", "-1", "-o", ".git/patches")
                try git("switch", "-q", "main")
                try git("am", "-q", ".git/patches/0001-feature-s.patch")
            }
        }
        try write("notes.txt", "unsaved notes\n")
        return place
    }
}
