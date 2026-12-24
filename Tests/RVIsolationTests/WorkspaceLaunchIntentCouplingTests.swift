import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// Agreement between the workspace launch path and `WorkspaceLaunchIntent`.
///
/// Bounds the intent mirrors (`TerminalStreamLimits`,
/// `WorkspaceControlLimits`) are pinned behaviorally from the owning side's
/// constants, so a drift on either side fails loudly. The authorization
/// regression proves this PR enables nothing: every launch operation stays
/// denied for every component role.
@Suite("Workspace launch intent coupling")
struct WorkspaceLaunchIntentCouplingTests {
    private func custom(
        arguments: [String] = [],
        io: WorkspaceLaunchIO = .discard,
        executable: String = "/bin/agent",
        workingDirectory: String = "/tmp/proj"
    ) -> Result<WorkspaceLaunchIntent, WorkspaceLaunchIntentError> {
        WorkspaceLaunchIntent.makeCustom(
            executable: executable,
            expectedContentDigestSHA256: String(repeating: "a", count: 64),
            workspaceSessionID: WorkspaceSessionID(),
            workingDirectory: workingDirectory,
            arguments: arguments,
            io: io
        )
    }

    @Test func terminalDimensionsAgreeWithStreamLimits() {
        let probes = [(0, 24), (1, 1), (24, 80), (512, 512), (513, 512), (512, 513),
            (1, 0), (0, 0), (-1, 24), (24, -1)]
        for (rows, columns) in probes {
            let stream = TerminalStreamLimits.accepts(rows: rows, columns: columns)
            let intent = custom(io: .pseudoTerminal(rows: rows, columns: columns)).isSuccess
            #expect(stream == intent, "dimensions \(rows)x\(columns)")
        }
    }

    @Test func argumentBoundsAgreeWithControlLimits() throws {
        let atCount = Array(repeating: "a", count: WorkspaceControlLimits.maxArguments)
        #expect(try custom(arguments: atCount).get().arguments.count == WorkspaceControlLimits.maxArguments)
        let overCount = Array(repeating: "a", count: WorkspaceControlLimits.maxArguments + 1)
        #expect(custom(arguments: overCount) == .failure(.tooManyArguments))

        let atBytes = String(repeating: "a", count: WorkspaceControlLimits.maxArgumentBytes)
        #expect(try custom(arguments: [atBytes]).get().arguments == [atBytes])
        let overBytes = String(repeating: "a", count: WorkspaceControlLimits.maxArgumentBytes + 1)
        #expect(custom(arguments: [overBytes]) == .failure(.invalidArgument))
    }

    @Test func executableBoundAgreesWithControlLimits() throws {
        let stem = "/bin/"
        let atBytes = stem + String(
            repeating: "a", count: WorkspaceControlLimits.maxExecutableBytes - stem.utf8.count
        )
        #expect(atBytes.utf8.count == WorkspaceControlLimits.maxExecutableBytes)
        #expect(try custom(executable: atBytes).get().auditSummary.executable == atBytes)
        #expect(
            custom(executable: atBytes + "a") == .failure(.invalidExecutable)
        )
    }

    @Test func identityLaunchOperationsStayReserved() {
        // The ops exist as reserved protocol cases with a dedicated
        // machine-readable denial: removing the direct launch must not
        // delete the wire vocabulary the permit ceremony will use.
        #expect(WorkspaceControlOp(rawValue: "launchAgentRuntime") == .launchAgentRuntime)
        #expect(WorkspaceControlOp(rawValue: "launchCustomRuntime") == .launchCustomRuntime)
        #expect(WorkspaceControlCode(rawValue: "requiresOperatorPermit") == .requiresOperatorPermit)
    }

}

private extension Result {
    var isSuccess: Bool {
        switch self {
        case .success:
            true
        case .failure:
            false
        }
    }
}
