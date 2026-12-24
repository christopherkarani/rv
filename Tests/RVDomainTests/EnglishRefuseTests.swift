import Testing
import RVDomain

@Suite("EnglishRefuseTests")
struct EnglishRefuseTests {
    @Test(arguments: [
        "npm publish",
        "mcp__linear__save_issue",
    ])
    func compile_deferredAnalyzerEnglish_refusesUnsupported(_ english: String) async throws {
        let result = try await FakeEnglishCompiler().compile(english)
        #expect(result == .refuse(.unsupported))
    }
}
