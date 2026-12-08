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

    @Test func boxDisksFollowContainerizationsBlockOrder() {
        // vda: init filesystem, vdb: container root filesystem, then mounts.
        #expect(BoxGuestDevices.containerization.project == "/dev/vdc")
        #expect(BoxGuestDevices.containerization.build == "/dev/vde")
    }

    @Test func boxFlagsMakeABoxRunOfTheWorkspace() throws {
        let id = String(repeating: "ab", count: 16)
        let options = try RunOptions.validate(
            root: "/state", image: "ghcr.io/christopherkarani/rv-agent:2026.12.0", workspace: "/Users/dev/app",
            cpus: 2, memoryMiB: 2048, relayPorts: [41000], forwardedEnvironment: [], command: ["/usr/local/bin/claude"],
            handshakeDescriptor: nil, nonce: nil, hostCPUs: 8, hostMemoryMiB: 16384,
            boxID: id, boxAgent: "claude", publishPorts: [5173]
        ).get()
        let box = try #require(options.box)
        #expect(box.project == "/Users/dev/app" && box.id.rawValue == id && box.agent == "claude")
        #expect(box.publishPorts == [5173])
        let incomplete = RunOptions.validate(
            root: "/state", image: "alpine", workspace: "/w", cpus: 1, memoryMiB: 512, relayPorts: [],
            forwardedEnvironment: [], command: ["/bin/sh"], handshakeDescriptor: nil, nonce: nil, hostCPUs: 8,
            hostMemoryMiB: 16384, boxID: id)
        #expect(incomplete == .failure(.box(BoxRunRequest.Refusal.incomplete.description)))
        let classic = try RunOptions.validate(
            root: "/state", image: "alpine", workspace: "/w", cpus: 1, memoryMiB: 512, relayPorts: [],
            forwardedEnvironment: [], command: ["/bin/sh"], handshakeDescriptor: nil, nonce: nil, hostCPUs: 8,
            hostMemoryMiB: 16384
        ).get()
        #expect(classic.box == nil)
    }

    @Test func layoutLivesUnderTheRunnersStateRoot() throws {
        let id = try #require(BoxProjectID(String(repeating: "0", count: 32)))
        let layout = BoxProjectVMLayout(stateRoot: "/state", project: id)
        #expect(layout.projectDisk.hasPrefix("/state/projects/"))
    }
}
