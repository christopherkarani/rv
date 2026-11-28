import Testing
@testable import RVService

struct RVDLaunchVersionTests {
    @Test func RVDLaunch_versionLine() {
        #if RV_TEST_OWNER_PRESENCE
        #expect(RVDLaunch.versionLine == "0.3.0 (rv-test-owner-presence build)")
        #else
        #expect(RVDLaunch.versionLine == "0.3.0")
        #endif
    }
}
