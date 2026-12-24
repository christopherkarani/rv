import Testing
@testable import RVDomain

@Test func scanBounds_defaultsMatchREQ016() {
    let bounds = ScanBounds.default
    #expect(bounds.maxDepth == 8)
    #expect(bounds.maxFiles == 10_000)
    #expect(bounds.maxTotalBytes == 268_435_456)
    #expect(bounds.maxFileBytes == 33_554_432)
    #expect(ScanBounds() == bounds)
}
