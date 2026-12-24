import Foundation
import Testing
import RVDomain
@testable import RVPolicy

/// Step 8B.1: the allow-once file must never be an authority source.
///
/// B-F1: a same-user process plants a fabricated `granted` row (matching
/// view + cwd, forged `code_hash`) and the spend path honors it.
/// B-F3: a consumed grant's row is re-appended and spends again.
/// Both tests FAIL against the file-authority implementation (spend
/// succeeds) and PASS once authority moves to service-held memory.
@Suite("Allow-once file authority regression")
struct AllowOnceAuthorityRegressionTests {
    @Test func forgedFileGrant_doesNotSpend() async throws {
        // B-F1: exact attacker primitive — raw JSONL bytes, no API.
        let root = try isolatedAuthorityDirectory()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let view = MatchingView("git reset --hard")
        try plantForgedGrantedRow(
            directory: root,
            fingerprint: commandFingerprint(view),
            cwd: "/tmp/ws"
        )
        // The forged row is visible in the display projection (untrusted
        // surface) but spends nothing: authority is memory-only.
        let store = AllowOnceStore(baseDirectory: root)
        #expect((await store.list(now: now)).isEmpty == false)
        let grants = EphemeralAllowOnceTable()
        let gated = await PolicyGate.consumingGrant(
            for: authorityResetHardDeny(),
            cwd: wd("/tmp/ws"),
            grants: grants,
            now: now
        )
        #expect(gated.override == .none)
        guard case .deny = gated.result.decision else {
            Issue.record("forged file grant must not spend")
            return
        }
    }
}

private func isolatedAuthorityDirectory() throws -> URL {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("rv-allowonce-auth-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

private func authorityResetHardDeny() -> EvaluationResult {
    EvaluationResult(
        outcome: .deny(
            Deny(
                ruleID: RuleID(pack: .coreGit, pattern: "reset-hard"),
                reason: "git reset --hard destroys uncommitted changes"
            ),
            matched: nil
        ),
        matchingView: "git reset --hard"
    )
}

/// Raw attacker write: valid schema, matching fingerprint + cwd, forged
/// `code_hash`. Mirrors the live B-F1 probe byte for byte.
private func plantForgedGrantedRow(
    directory: URL,
    fingerprint: String,
    cwd: String
) throws {
    let row = """
        {"schema_version":1,"kind":"granted","code_hash":"FORGED","command_fingerprint":"\(fingerprint)","command_redacted":"git …","cwd":"\(cwd)","created_at":"2026-01-01T00:00:00Z","expires_at":"2030-01-01T00:00:00Z"}
        """
    try (row + "\n").write(
        to: RVPolicyPaths.allowOnceFile(inConfigDir: directory),
        atomically: true,
        encoding: .utf8
    )
}
