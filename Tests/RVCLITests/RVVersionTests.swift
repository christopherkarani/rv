import Testing
@testable import RVCLI
import ArgumentParser

struct RVVersionTests {
    @Test func rvVersion() {
        #expect(RV.configuration.version == "0.3.3")
    }
}
