import Foundation
import Testing
@testable import RVIsolation

/// `"\(error)"` on an isolation failure reads as a sentence, never as the
/// case name (`invalid agent command: commandExecutableMustBeAbsolute.`).
@Suite struct IsolationApplyErrorTextTests {
    /// Case and its name. `cancelled` is the one name that is also the right word.
    static let all: [(IsolationApplyError, String?)] = [
        (.backendUnavailable, "backendUnavailable"), (.backendMismatch, "backendMismatch"),
        (.workspaceMustBeAbsolute, "workspaceMustBeAbsolute"), (.workspaceDoesNotExist, "workspaceDoesNotExist"),
        (.workspacePathUnresolvable, "workspacePathUnresolvable"), (.workspacePathUnsafe, "workspacePathUnsafe"),
        (.workspaceContainsInodeAlias, "workspaceContainsInodeAlias"),
        (.workspaceInodeBoundaryFailed, "workspaceInodeBoundaryFailed"),
        (.containedGuaranteesUnsupported, "containedGuaranteesUnsupported"),
        (.profileNotApplicable, "profileNotApplicable"), (.resourceStagingFailed("link"), "resourceStagingFailed"),
        (.processSpawnFailed, "processSpawnFailed"),
        (.commandExecutableMustBeAbsolute, "commandExecutableMustBeAbsolute"),
        (.commandContainsNUL, "commandContainsNUL"), (.sessionRecordFailed, "sessionRecordFailed"),
        (.seatbeltNotEstablished, "seatbeltNotEstablished"), (.lifetimeBoundaryFailed, "lifetimeBoundaryFailed"),
        (.cancelled, nil), (.workspaceUnresolved("liveOwner"), "workspaceUnresolved"),
    ]

    @Test func everyCaseReadsAsTextNotItsName() {
        for (error, caseName) in Self.all {
            let text = "\(error)"
            #expect(text.isEmpty == false)
            if let caseName {
                #expect(text.contains(caseName) == false, "\(caseName)")
                // What a failed launch test prints names this error, no other.
                #expect(isolationApplyErrorName(error).hasPrefix(caseName))
            }
            #expect(text.contains("IsolationApplyError") == false)
        }
        #expect("\(IsolationApplyError.commandExecutableMustBeAbsolute)" == "the command must be an absolute path")
    }

    /// `workspaceUnresolved` carries a reason code. Each one the supervisor
    /// passes reads as words about this project, with no code in it.
    @Test func unresolvedWorkspaceReadsAsItsReason() {
        let reasons: [WorkspaceRecoveryBlock.Reason] = [
            .publicationConflict, .missingVolume, .ambiguousOwnership, .ambiguousSavedTree,
            .unprovenProcess, .unrelatedMount, .tornLog, .corrupt,
        ]
        let errors: [WorkspaceSessionError] = [.ownedByLiveProcess(nil), .recoveryInProgress(UUID())]
            + reasons.map { .unresolvedWorkspace(WorkspaceRecoveryBlock(workspace: nil, reason: $0)) }
        var texts: Set<String> = []
        for error in errors {
            let failure = WorkspaceSessionFailure.isolation(error)
            guard case .workspaceUnresolved(let code) = failure else {
                Issue.record("\(error) is not workspaceUnresolved")
                continue
            }
            let text = "\(failure)"
            #expect(text.contains("this project's protected workspace"), "\(code): \(text)")
            // `corrupt` is a code and the right word; the rest are camel case.
            #expect(code == "corrupt" || text.contains(code) == false, "\(code): \(text)")
            texts.insert(text)
        }
        #expect(texts.count == errors.count)
        #expect("\(IsolationApplyError.workspaceUnresolved("liveOwner"))"
            == "another rv process holds this project's protected workspace")
        #expect("\(IsolationApplyError.workspaceUnresolved(BoxVMEnding.stillStopping))"
            == "this project's last box has not stopped yet: try again in a minute")
    }

    /// Payloads are operator text: quoted and escaped, so no newline or ESC
    /// reaches a log line raw.
    @Test func payloadsAreEscaped() {
        let text = "\(IsolationApplyError.resourceStagingFailed("a\n\u{1B}[2J"))"
        #expect(text.contains("\n") == false)
        #expect(text.contains("\u{1B}") == false)
    }
}
