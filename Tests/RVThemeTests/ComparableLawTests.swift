import RVTestLaws
import Testing
@testable import RVTheme

@Test func colorDepthIsAStrictTotalOrder() {
    #expect(strictTotalOrderViolations(ColorDepth.allCases) == [])
    #expect(ColorDepth.allCases.max() == .truecolor)
}
