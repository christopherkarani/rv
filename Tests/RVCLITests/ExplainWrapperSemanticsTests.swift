import Foundation
import Testing
import RVDomain
import RVTheme
@testable import RVCLI

@Suite("Explain wrapper semantics")
struct ExplainWrapperSemanticsTests {
    @Test func explain_bashDashC_matchesDirectGitAction() async throws {
        let direct = try await explain("git reset --hard")
        let wrapped = try await explain("bash -c 'git reset --hard'")
        #expect(direct.stdout.contains("Decision: DENY"))
        #expect(wrapped.stdout.contains("Decision: DENY"))
        #expect(direct.stdout.contains("reset --hard"))
        #expect(wrapped.stdout.contains("reset --hard"))
        #expect(wrapped.stdout.contains("Wrappers"))
        #expect(wrapped.stdout.contains("bash"))
    }
}

private func explain(_ command: String) async throws -> CLIResult {
    try await CommandRun.run(
        kind: .explainAll,
        command: command,
        probe: ThemeProbe(
            stdinIsTTY: true,
            stdoutIsTTY: true,
            jsonFlag: false,
            robotFlag: false,
            plainFlag: true,
            noColorFlag: false,
            ci: false,
            noColorEnv: false,
            termDumb: false
        ),
        requested: .automatic,
        cwd: "/tmp/ws",
        allowOnceDirectory: try isolatedAllowOnceDirectory(),
        home: try isolatedHome()
    )
}
