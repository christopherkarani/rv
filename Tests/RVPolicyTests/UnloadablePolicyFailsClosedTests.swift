import Foundation
import Testing
import RVDomain
import RVHistory
import RVPolicy

/// A `policy.toml` that exists but does not load is an error state, never
/// "no policy": a rules-only save does not reset its safety level and allow
/// paths to defaults, and an agent's rule cannot skip a cooldown rv cannot
/// see. (The safety-level overlay degrades on purpose:
/// `OptionalOverlayDegradeTests`.)
struct UnloadablePolicyFailsClosedTests {
    static let garbage = "schema_version = 1\n[[rule\n"

    private func scratch() throws -> (HomeDirectory, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rv-unloadable-\(UUID().uuidString)", isDirectory: true)
        let workspace = root.appendingPathComponent("ws", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        return (try #require(HomeDirectory(validating: root.path)), workspace)
    }

    private func cleanup(_ home: HomeDirectory) {
        try? FileManager.default.removeItem(atPath: home.rawValue)
    }

    private func writeRepoPolicy(_ text: String, in workspace: URL) throws {
        let dir = workspace.appendingPathComponent(".rv", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(text.utf8).write(to: dir.appendingPathComponent("policy.toml"))
    }

    @Test func rulesOnlySaveRefusesARepoFileThatDoesNotLoad() throws {
        let (home, workspace) = try scratch()
        defer { cleanup(home) }
        try writeRepoPolicy(Self.garbage, in: workspace)
        let store = TypedRuleStore(baseDirectory: RVPolicyPaths.configDirectory(home: home))
        let rule = TypedRule(
            id: RuleID(pack: .typedGit, pattern: "t-reset"), predicate: .gitReset(mode: .hard),
            verdict: .deny, origin: .repo)
        #expect(throws: TypedRuleStoreError.invalidFile) { try store.saveRepo([rule], workspace: workspace) }
        let kept = try String(contentsOf: workspace.appendingPathComponent(".rv/policy.toml"), encoding: .utf8)
        #expect(kept == Self.garbage)
    }

    @Test func agentRuleRefusesWhenTheOtherLayerDoesNotLoad() throws {
        let (home, workspace) = try scratch()
        defer { cleanup(home) }
        try writeRepoPolicy(Self.garbage, in: workspace)
        let session = PolicyWorkspace(home: home, workspace: workspace)
        let agent = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "t-push"), verdict: .deny,
            predicate: .gitPush(force: .any, branch: nil))
        #expect(throws: TypedRuleStoreError.invalidFile) {
            try session.saveRule(agent, layer: .machine, now: Date(), by: .unasked(.agentRule))
        }
        // The owner's own save does not read the other layer.
        guard case .saved = try session.saveRule(agent, layer: .machine, now: Date(), by: .testOwner) else {
            Issue.record("expected the owner's rule to save")
            return
        }
    }
}
