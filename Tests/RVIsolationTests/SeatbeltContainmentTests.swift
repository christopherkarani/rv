#if os(macOS)
import Foundation
import RVDomain
import Testing
@testable import RVIsolation

/// Darwin kernel edges this suite encodes before production code:
/// 10. contained + `seatbelt()`: `touch` inside workspace → `exitStatus == 0`,
///     file exists, established `.contained` first-slice, family `.seatbelt`
/// 11. contained + `seatbelt()`: `touch` outside workspace (sibling path) →
///     `exitStatus != 0`, file absent, established still `.contained` / `.seatbelt`
/// 12. contained + `seatbelt()`: `/bin/sh -c '/usr/bin/touch OUTSIDE'` → same as 11
///     (inheritance)
/// 13. observed + workspace + `IsolationBackends.apply`: `touch` outside succeeds
///     (control: the production door does not secretly sandbox observed)
/// 14. contained + differing `RepositoryRoot`: write under the repo root but
///     outside the workspace is blocked
/// Missing `/usr/bin/sandbox-exec` must fail these tests — do not skip.
@Suite("SeatbeltContainment")
struct SeatbeltContainmentTests {
    @Test func observed_touchOutsideWorkspace_succeeds_notSecretlySandboxed() async throws {
        let tree = try ContainmentTree()
        defer { tree.tearDown() }

        let outside = tree.siblingURL.appendingPathComponent("observed-outside.txt").path
        let result = await IsolationBackends.applyOffPool(
            tree.observed,
            command: IsolatedCommand(executable: "/usr/bin/touch", arguments: [outside])!
        )
        switch result {
        case .success(let run):
            #expect(run.exitStatus == 0)
            #expect(FileManager.default.fileExists(atPath: outside))
            switch run.established {
            case .observed:
                #expect(run.session == nil)
            case .mediated:
                Issue.record("observed control must not establish mediated")
            case .seatbelt:
                Issue.record("observed control must not establish seatbelt")
            case .microvm:
                Issue.record("must not establish a micro-VM")
            }
        case .failure(let error):
            recordUnexpectedContainmentError(error, expected: "unsandboxed observed outside touch")
        }
    }
}

private func recordUnexpectedContainmentError(
    _ error: IsolationApplyError,
    expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    switch error {
    case .backendUnavailable:
        Issue.record("expected \(expected), got backendUnavailable", sourceLocation: sourceLocation)
    case .backendMismatch:
        Issue.record("expected \(expected), got backendMismatch", sourceLocation: sourceLocation)
    case .workspaceMustBeAbsolute:
        Issue.record("expected \(expected), got workspaceMustBeAbsolute", sourceLocation: sourceLocation)
    case .workspaceDoesNotExist:
        Issue.record("expected \(expected), got workspaceDoesNotExist", sourceLocation: sourceLocation)
    case .workspacePathUnresolvable:
        Issue.record(
            "expected \(expected), got workspacePathUnresolvable",
            sourceLocation: sourceLocation
        )
    case .workspacePathUnsafe:
        Issue.record("expected \(expected), got workspacePathUnsafe", sourceLocation: sourceLocation)
    case .workspaceContainsInodeAlias:
        Issue.record("expected \(expected), got workspaceContainsInodeAlias", sourceLocation: sourceLocation)
    case .workspaceInodeBoundaryFailed:
        Issue.record("expected \(expected), got workspaceInodeBoundaryFailed", sourceLocation: sourceLocation)
    case .containedGuaranteesUnsupported:
        Issue.record(
            "expected \(expected), got containedGuaranteesUnsupported",
            sourceLocation: sourceLocation
        )
    case .profileNotApplicable:
        Issue.record("expected \(expected), got profileNotApplicable", sourceLocation: sourceLocation)
    case .resourceStagingFailed(let detail):
        Issue.record(
            "expected \(expected), got resourceStagingFailed(\(detail))",
            sourceLocation: sourceLocation
        )
    case .processSpawnFailed:
        Issue.record("expected \(expected), got processSpawnFailed", sourceLocation: sourceLocation)
    case .commandContainsNUL:
        Issue.record("unexpected NUL command rejection")
    case .commandExecutableMustBeAbsolute, .sessionRecordFailed, .seatbeltNotEstablished, .lifetimeBoundaryFailed, .cancelled, .workspaceUnresolved:
        Issue.record(
            "expected \(expected), got commandExecutableMustBeAbsolute",
            sourceLocation: sourceLocation
        )
    }
}
#endif
