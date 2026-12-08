import Testing
@testable import RVMicroVMCore

/// `BoxProjectVM.swift` is symlinked from Sources/RVIsolation; the plans are
/// tested there (BoxProjectVMTests, Linux CI). These pin what this package
/// relies on: the file compiles here and agrees with the runner's bounds.
@Suite("Box project VM in the runner")
struct BoxProjectVMCoreTests {
    @Test func relayBoundMatchesTheRunner() {
        #expect(BoxRelayPlan.maxPorts == RunOptions.maxRelayPorts)
    }

    @Test func defaultSizeMatchesTheRunner() {
        #expect(RunOptions.defaultCPUs == 2)
        #expect(RunOptions.defaultMemoryMiB == 2048)
    }

    @Test func layoutLivesUnderTheRunnersStateRoot() throws {
        let id = try #require(BoxProjectID(String(repeating: "0", count: 32)))
        let layout = BoxProjectVMLayout(stateRoot: "/state", project: id)
        #expect(layout.projectDisk.hasPrefix("/state/projects/"))
    }
}
