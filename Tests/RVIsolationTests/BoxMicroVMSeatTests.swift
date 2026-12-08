import Testing
@testable import RVIsolation

/// The supervisor's hook into the box runner: a launch of rv's agent image
/// becomes a boxed agent run with the project's VM name and the agent seat.
@Suite("Box micro-VM seat")
struct BoxMicroVMSeatTests {
    static let agentImage = BoxAgentImage.current.reference

    @Test func agentImageLaunchesGetTheProjectsVMAndSeat() throws {
        let profile = MicroVMProfile(workspacePath: "/Users/ada/app", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let command = try #require(IsolatedCommand(executable: "/usr/local/bin/codex", arguments: ["--full-auto"]))
        let spawn = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [41000],
            forwardedNames: ["HTTPS_PROXY"], nonce: "n", command: command)
        let id = try #require(BoxProjectIdentity.id(forCanonicalProject: "/Users/ada/app"))
        #expect(spawn.arguments == [
            "/opt/rv/rv-microvm", "run", "--root", "/s", "--image", Self.agentImage, "--workspace", "/Users/ada/app",
            "--box-id", id.rawValue, "--box-agent", "codex",
            "--relay-port", "41000", "--forward-env", "HTTPS_PROXY",
            "--handshake-fd", "3", "--nonce", "n", "--", "/usr/local/bin/codex", "--full-auto",
        ])
    }

    @Test func otherImagesAndCommandsStayOneShot() throws {
        let alpine = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "alpine:3.20")))
        let claude = try #require(IsolatedCommand(executable: "/usr/local/bin/claude", arguments: []))
        #expect(microVMBoxSeat(profile: alpine, command: claude) == nil)
        let agent = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let shell = try #require(IsolatedCommand(executable: "/bin/sh", arguments: []))
        #expect(microVMBoxSeat(profile: agent, command: shell) == nil)
        // The image's agent name, but not its binary: not a seat.
        let elsewhere = try #require(IsolatedCommand(executable: "/tmp/claude", arguments: []))
        #expect(microVMBoxSeat(profile: agent, command: elsewhere) == nil)
        #expect(microVMBoxSeat(profile: agent, command: claude)?.agent == "claude")
        let mac = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "dev", guest: .macOS)))
        #expect(microVMBoxSeat(profile: mac, command: claude) == nil)
    }
}
