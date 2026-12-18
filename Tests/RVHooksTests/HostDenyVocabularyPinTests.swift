import Testing
import RVDomain
@testable import RVHooks

/// Stop text reads command words from `CommandVocabulary`, so a rename
/// switches every stop at once; no stop names an unlock word.
@Suite("Host deny text vocabulary pins")
struct HostDenyVocabularyPinTests {
    @Test func repairLinesUseTheTableSpelling() {
        let doctor = CommandVocabulary.Command.doctor.invocation
        #expect(doctor == "rv doctor")
        #expect(ownerRunsLine(doctor) == "Don't retry it yet. Ask your user to run  rv doctor.")
        #expect(ownerRunsYouLine(doctor) == "rv doctor  finds and fixes it")
        #expect(ownTerminalLine().contains(CommandVocabulary.Alias.unlock.invocation) == false)
        #expect(ownTerminalLine().contains(CommandVocabulary.Command.allowOnce.invocation) == false)
    }

    @Test func verdictWordsAreTheTableGlyph() {
        let notice = StopNotice(subject: "x", rule: "a.b/c", why: "w", who: "o")
        #expect(notice.verdictLine == "\(CommandVocabulary.Glyph.stopped.rawValue) \(CommandVocabulary.Glyph.stopped.word) · w")
    }
}
