import Foundation
import Testing
import RVDomain

struct PolicyDocumentTests {
    @Test func typedRule_dropsEnglish() {
        let row = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "force-push-main"),
            verdict: .deny,
            predicate: .gitPush(force: .exactly(.force), branch: "main"),
            english: "Never allow force-push to main"
        )
        #expect(row.english == "Never allow force-push to main")
        let typed = row.typedRule(origin: .machine)
        #expect(typed.id == row.id)
        #expect(typed.predicate == row.predicate)
        #expect(typed.verdict == .deny)
        #expect(typed.origin == .machine)
    }

    @Test func emptyEnglish_becomesNil() {
        let row = PolicyDocumentRule(
            id: RuleID(pack: .typedGit, pattern: "force-push-main"),
            verdict: .deny,
            predicate: .gitPush(force: .exactly(.force), branch: "main"),
            english: "   "
        )
        #expect(row.english == nil)
    }
}
