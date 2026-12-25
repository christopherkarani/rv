import RVDomain
import Testing

@Suite("What of rv box works on Linux")
struct LinuxBoxSupportTests {
    /// A part opens in the pull request that proves it. This list grows with it.
    @Test func onlyProvedPartsAreOpen() {
        let open = LinuxBoxFeature.allCases.filter(LinuxBoxSupport.isOpen)
        #if RV_LINUX_BOX
        #expect(open == LinuxBoxFeature.allCases)
        #else
        #expect(open.isEmpty)
        #endif
    }
}
