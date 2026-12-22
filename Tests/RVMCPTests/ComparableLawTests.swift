import RVTestLaws
import Testing
@testable import RVMCP

@Test func landlockABIIsAStrictTotalOrder() {
    let samples = [1, 2, 3, 4, 5, 6, 7].compactMap(LandlockABI.init)
    #expect(samples.count == 7)
    #expect(strictTotalOrderViolations(samples) == [])
}

@Test func mcpToolDecisionFollowsTheVerdictOrder() {
    #expect(strictTotalOrderViolations(MCPToolDecision.allCases) == [])
    #expect(MCPToolDecision.allCases.sorted() == [.allow, .ask, .deny])
    for a in MCPToolDecision.allCases {
        for b in MCPToolDecision.allCases {
            #expect((a < b) == (a.verdict < b.verdict))
        }
    }
}
