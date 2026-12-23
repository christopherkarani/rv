import ArgumentParser
import Foundation
import Testing
import RVDomain
import RVPolicy
@testable import RVCLI
import RVHistory
import RVIPC

/// F4b: only `rv rule` on this machine gives a rule an end. A share is
/// permanent, so it can never bring a one-hour rule that replaces the
/// owner's rule and then ends, leaving nothing.
struct PolicyShareExpiryTests {
    static let push: PolicyPredicate = .gitPush(force: .any, branch: nil)

    private func scratch() throws -> (HomeDirectory, URL) {
        let home = try isolatedHome()
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-f4b-ws-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return (home, workspace)
    }

    private func cleanup(_ home: HomeDirectory, _ workspace: URL) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: home.rawValue, isDirectory: true))
        try? FileManager.default.removeItem(at: workspace)
    }

    private static let endingShare = """
        schema_version = 1

        [[rule]]
        id = "typed.git:t-deny"
        verdict = "deny"
        predicate = "gitPush"
        expires_at = "1"

        """

    @Test func applyRefusesAShareThatGivesARuleAnEnd() async throws {
        let (home, workspace) = try scratch()
        defer { cleanup(home, workspace) }
        let ask = PolicyDocumentRule(id: RuleID(pack: .typedGit, pattern: "t-ask"), verdict: .ask, predicate: Self.push)
        try PolicyWorkspace(home: home).upsert(ask, layer: .machine, now: Date())
        let share = workspace.appendingPathComponent("share.toml")
        try Self.endingShare.write(to: share, atomically: true, encoding: .utf8)
        let out = CLIOutputCapture()
        try await withCLIProcess(
            home: home, workspacePath: workspace.path, ownerAuthOutcome: .authenticated, output: out
        ) {
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([share.path]).run()
            }
            await #expect(throws: ExitCode(1)) {
                try await Policy.Apply.parse([share.path, "--save"]).run()
            }
            #expect(throws: ExitCode(2)) {
                try Policy.Validate.parse([share.path]).run()
            }
        }
        #expect(out.stderr.contains("a shared policy cannot give a rule an end"), "\(out.stderr)")
        #expect(out.stderr.contains("> remove the expires_at line; rules from a share are permanent"), "\(out.stderr)")
        #expect(out.stdout.contains("apply") == false, "\(out.stdout)")
        #expect(try PolicyWorkspace(home: home).loadMachineDocument().rules == [ask])
    }

    @Test func exportLeavesOutARuleThatEnds() async throws {
        let (home, workspace) = try scratch()
        defer { cleanup(home, workspace) }
        let session = PolicyWorkspace(home: home)
        let kept = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "t-reset"), verdict: .deny, predicate: .gitReset(mode: .hard))
        try session.upsert(kept, layer: .machine, now: Date())
        let agent = PolicyDocumentRule(id: RuleID(pack: .typedGit, pattern: "t-push"), verdict: .deny, predicate: Self.push)
        guard case .saved = try session.saveRule(agent, layer: .machine, now: Date(), by: .unasked(.agentRule)) else {
            Issue.record("expected the agent's rule to save")
            return
        }
        let out = CLIOutputCapture()
        try await withCLIProcess(home: home, workspacePath: workspace.path, output: out) {
            try await Policy.Export.parse([]).run()
        }
        #expect(out.stdout.contains("expires_at") == false, "\(out.stdout)")
        #expect(try PolicyDocumentTOML.parseShare(out.stdout).rules == [kept])
        #expect(out.stderr.contains("Left out 1 rule that ends on its own"), "\(out.stderr)")
        #expect(out.stderr.contains("rv rule keep <id>"), "\(out.stderr)")
    }
}
