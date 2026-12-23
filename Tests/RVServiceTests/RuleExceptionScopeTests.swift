import Foundation
import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// `rv protect git allow "git push --force"`: one command, one project
/// (Chris, 22 Dec 2026). The rest of the line still stops.
@Suite("rule exceptions free one command", .timeLimit(.minutes(4)))
struct RuleExceptionScopeTests {
    static func decision(_ command: String, place: LeanStopsTests.Place, allowlist: AllowlistSnapshot = .empty) async -> Decision {
        let world = LiveEvaluateWorld(
            home: place.lean, gated: EvaluationWorld.assemble(home: place.lean, snapshots: nil, catalog: nil).withoutJudge(),
            allowlist: { _, _ in allowlist })
        return await world.peekVerdict(command: ShellCommand(rawValue: command), cwd: place.cwd).shown.decision
    }

    private static func decision(_ command: String, everywhere: Bool = false) async throws -> Decision {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        try GitFixture.git(["checkout", "-q", "feature"], in: place.repo)
        let entry = AllowlistEntry(
            selector: .rule(RuleID(pack: .coreGit, pattern: "push-force-long")), reason: "r", addedAt: Date(),
            repo: everywhere ? nil : place.cwd.rawValue)
        return await Self.decision(command, place: place, allowlist: AllowlistSnapshot(entries: [entry]))
    }

    @Test(arguments: [
        "git push --force", "git push --force origin feature", "git push --force origin HEAD",
        "git push --force origin feature && echo hi", "git fetch && git push --force",
    ])
    func theCommandRuns(_ command: String) async throws {
        #expect(try await Self.decision(command) == .allow, "\(command)")
    }

    @Test(arguments: [
        "git push --force origin feature && git reset --hard", "git push --force origin feature; rm -rf ~",
        "git push --force; git stash clear", "bash -c 'git push --force && rm -rf /'",
        "git push --force origin main", "git push --force origin feature:main", "git push --force origin +HEAD:refs/heads/master",
        "git push --force --all", "git push --force --mirror origin", "git push --force --a\"ll\" origin",
    ])
    func theRestStillStops(_ command: String) async throws {
        #expect(try await Self.decision(command) != .allow, "\(command)")
    }

    /// `--everywhere` says that main is included; a wipe never is.
    @Test func everywhereCoversMain_neverAWipe() async throws {
        #expect(try await Self.decision("git push --force origin main", everywhere: true) == .allow)
        #expect(try await Self.decision("git push --force origin main && rm -rf ~", everywhere: true) != .allow)
        #expect(try await Self.decision("git push --force origin main && git reset --hard", everywhere: true) != .allow)
    }

    /// Outside the project it names, the exception is not there.
    @Test func anotherProjectStillStops() async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let entry = AllowlistEntry(
            selector: .rule(RuleID(pack: .coreGit, pattern: "push-force-long")), reason: "r", addedAt: Date(), repo: "/some/other")
        #expect(await Self.decision(
            "git push --force origin feature", place: place, allowlist: AllowlistSnapshot(entries: [entry])) != .allow)
    }

    /// What a tool's page says runs and can be undone is what the host does.
    @Test func undoableOnThePage_runsOnceACopyIsKept() async throws {
        for (command, runs) in [("git branch -D feature", true), ("git restore README.md", true), ("git checkout -- README.md", true),
                                ("git reset --hard", false)] {
            let place = try LeanStopsTests.place()
            defer { LeanStopsTests.remove(place) }
            try "changed".write(to: place.repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            let verdict = await LeanStopsTests.verdict(command, home: place.lean, cwd: place.cwd)
            let stops = verdict.result.decision != .allow
                && GatedEvaluate.runsWithWayBack(verdict.result, command: ShellCommand(rawValue: command), cwd: place.cwd) == false
            #expect(stops != runs, "\(command): \(verdict.result.decision)")
        }
    }
}
