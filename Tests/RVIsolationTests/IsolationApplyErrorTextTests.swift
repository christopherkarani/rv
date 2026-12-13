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
        (.cancelled, nil), (.workspaceUnresolved("demo"), "workspaceUnresolved"),
    ]

    @Test func everyCaseReadsAsTextNotItsName() {
        for (error, caseName) in Self.all {
            let text = "\(error)"
            #expect(text.isEmpty == false)
            if let caseName {
                #expect(text.contains(caseName) == false, "\(caseName)")
            }
            #expect(text.contains("IsolationApplyError") == false)
        }
        #expect("\(IsolationApplyError.commandExecutableMustBeAbsolute)" == "the command must be an absolute path")
    }

    /// Payloads are operator text: quoted and escaped, so no newline or ESC
    /// reaches a log line raw.
    @Test func payloadsAreEscaped() {
        let text = "\(IsolationApplyError.resourceStagingFailed("a\n\u{1B}[2J"))"
        #expect(text.contains("\n") == false)
        #expect(text.contains("\u{1B}") == false)
    }
}
