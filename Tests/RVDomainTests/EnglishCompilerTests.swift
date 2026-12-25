import Foundation
import Testing
import RVDomain

@Suite("EnglishCompilerTests")
struct EnglishCompilerTests {
    @Test func previewDraft_isTypedRuleNotEnglish() throws {
        let preview = TypedRulePreview(
            sentence: "Always block force-push to main",
            rule: PolicyDocumentRule(
                id: RuleID(pack: .typedGit, pattern: "force-push-main"),
                verdict: .deny,
                predicate: .gitPush(force: .exactly(.force), branch: "main")
            ),
            allowedToSave: true
        )
        let data = try JSONEncoder().encode(preview)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(json.contains("gitPush") == true)
        #expect(json.contains("\"verdict\":\"deny\"") == true)
        let decoded = try JSONDecoder().decode(TypedRulePreview.self, from: data)
        #expect(decoded == preview)
    }
}
