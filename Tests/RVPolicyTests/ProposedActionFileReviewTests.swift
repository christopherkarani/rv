import Testing
import RVDomain
@testable import RVPolicy

@Suite("ProposedAction.file review surfaces")
struct ProposedActionFileReviewTests {
    @Test func rulePinning_fileActionSecretPath_hardStopsWithoutFakeCommand() {
        let action = ProposedAction.file(
            FileAction(
                fingerprint: ActionFingerprint(rawValue: "file:claude:::read:.env"),
                file: FileToolAction(kind: .read, path: FileToolPath(rawValue: ".env"))
            )
        )
        #expect(RulePinning.hardStop(in: action) == .secretPath)
        #expect(action.supportingCommand == nil)
    }
}
