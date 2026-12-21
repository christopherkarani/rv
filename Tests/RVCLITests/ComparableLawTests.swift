import RVTestLaws
import Testing
@testable import RVCLI

@Suite struct CLIComparableLawTests {
    @Test func mcpGlanceHealth() {
        #expect(strictTotalOrderViolations([MCPGlance.Health.ready, .needsYou, .notRouted]) == [])
    }

    @Test func tuneWorry() {
        #expect(strictTotalOrderViolations([TuneWorry.review, .block]) == [])
        #expect(TuneWorry.review < .block)
    }
}
