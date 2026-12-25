import Testing
@testable import RVIsolation

/// Fails the test with the case name of the error it got.
func recordUnexpectedApplyError(
    _ error: IsolationApplyError,
    expected: String,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    Issue.record("expected \(expected), got \(isolationApplyErrorName(error))", sourceLocation: sourceLocation)
}

/// The case name; `"\(error)"` is the sentence a person reads.
func isolationApplyErrorName(_ error: IsolationApplyError) -> String {
    switch error {
    case .backendUnavailable:
        return "backendUnavailable"
    case .backendMismatch:
        return "backendMismatch"
    case .workspaceMustBeAbsolute:
        return "workspaceMustBeAbsolute"
    case .workspaceDoesNotExist:
        return "workspaceDoesNotExist"
    case .workspacePathUnresolvable:
        return "workspacePathUnresolvable"
    case .workspacePathUnsafe:
        return "workspacePathUnsafe"
    case .workspaceContainsInodeAlias:
        return "workspaceContainsInodeAlias"
    case .workspaceInodeBoundaryFailed:
        return "workspaceInodeBoundaryFailed"
    case .containedGuaranteesUnsupported:
        return "containedGuaranteesUnsupported"
    case .profileNotApplicable:
        return "profileNotApplicable"
    case .resourceStagingFailed(let item):
        return "resourceStagingFailed(\(item))"
    case .processSpawnFailed:
        return "processSpawnFailed"
    case .commandContainsNUL:
        return "commandContainsNUL"
    case .commandExecutableMustBeAbsolute:
        return "commandExecutableMustBeAbsolute"
    case .sessionRecordFailed:
        return "sessionRecordFailed"
    case .seatbeltNotEstablished:
        return "seatbeltNotEstablished"
    case .lifetimeBoundaryFailed:
        return "lifetimeBoundaryFailed"
    case .cancelled:
        return "cancelled"
    case .workspaceUnresolved(let reason):
        return "workspaceUnresolved(\(reason))"
    }
}
