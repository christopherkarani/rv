import Foundation
import RVDomain
import RVHistory
import RVPolicy

extension GatedEvaluate {
    /// Wire-path `peek` plus, under observe, the verdict enforce would
    /// return (ServiceRuntime explain).
    func peekVerdict(
        _ request: EvaluationRequest,
        cwd: WorkingDirectory?,
        home: HomeDirectory? = nil,
        grants: EphemeralAllowOnceTable,
        now: Date,
        allowlist: @escaping @Sendable () -> AllowlistSnapshot,
        host: LedgerHost = .tty,
        tool: LedgerTool = .bash
    ) async -> GatedVerdict {
        await gatedVerdict(
            .peek,
            request,
            cwd: cwd,
            home: home,
            grants: grants,
            now: now,
            allowlist: allowlist,
            host: host,
            tool: tool,
            previewsWouldBe: true,
            inputs: Self.liveInputs(home: home, cwd: cwd, host: host)
        )
    }
}
