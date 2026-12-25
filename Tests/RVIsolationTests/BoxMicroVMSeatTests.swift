import Foundation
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

    /// Linux: with someone at the terminal, a box port's question goes there.
    @Test func onlyALaunchWithSomeoneAtItsTerminalAsksAboutPorts() throws {
        let options = try #require(MicroVMLaunchOptions(image: Self.agentImage))
        let codex = try #require(IsolatedCommand(executable: "/usr/local/bin/codex", arguments: []))
        func asks(_ options: MicroVMLaunchOptions) -> Bool {
            microVMSpawnCommand(
                helper: "/opt/rv/rv-microvm", claim: nil, profile: MicroVMProfile(workspacePath: "/w", options: options),
                stateRoot: "/s", relayPorts: [], forwardedNames: [], nonce: "n", command: codex
            ).arguments.prefix { $0 != "--" }.contains("--ask-ports")
        }
        #expect(asks(options) == false && asks(options.askingPorts()))
        // As the host gets it; a launch that doesn't ask reads as it always did.
        let sent = try JSONEncoder().encode(options.askingPorts())
        #expect(try JSONDecoder().decode(MicroVMLaunchOptions.self, from: sent) == options.askingPorts())
        #expect(try String(decoding: JSONEncoder().encode(options), as: UTF8.self).contains("asksPorts") == false)
        // A macOS guest has its own window.
        let mac = try #require(MicroVMLaunchOptions(image: "tahoe", guest: .macOS))
        #expect(mac.askingPorts() == mac)
    }

    @Test func aBoxSeatCarriesItsHomeStageToken() throws {
        let profile = MicroVMProfile(workspacePath: "/Users/ada/app", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let codex = try #require(IsolatedCommand(executable: "/usr/local/bin/codex", arguments: []))
        let token = String(repeating: "c4", count: 16)
        let spawn = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: codex, homeStage: token)
        let agent = try #require(spawn.arguments.firstIndex(of: "--box-agent"))
        #expect(Array(spawn.arguments[(agent + 2)...].prefix(2)) == ["--box-home-stage", token])
        let bad = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: codex, homeStage: "../x")
        #expect(bad.arguments.contains("--box-home-stage") == false)
        // Not a seat: no home stage either.
        let alpine = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "alpine:3.20")))
        let oneShot = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: alpine, stateRoot: "/s", relayPorts: [],
            forwardedNames: [], nonce: "n", command: codex, homeStage: token)
        #expect(oneShot.arguments.contains("--box-home-stage") == false)
    }

    @Test func otherImagesAndCommandsStayOneShot() throws {
        let alpine = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "alpine:3.20")))
        let claude = try #require(IsolatedCommand(executable: "/usr/local/bin/claude", arguments: []))
        #expect(microVMBoxSeat(profile: alpine, command: claude) == nil)
        let agent = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let shell = try #require(IsolatedCommand(executable: "/bin/sh", arguments: []))
        // The image's agent name, but not its binary: no agent's seat.
        let elsewhere = try #require(IsolatedCommand(executable: "/tmp/claude", arguments: []))
        #if os(Linux)
        // There is no one-shot VM there: any command of the image has a seat.
        #expect(microVMBoxSeat(profile: agent, command: shell)?.agent == "shell")
        #expect(microVMBoxSeat(profile: agent, command: elsewhere)?.agent == "shell")
        #else
        #expect(microVMBoxSeat(profile: agent, command: shell) == nil)
        #expect(microVMBoxSeat(profile: agent, command: elsewhere) == nil)
        #endif
        #expect(microVMBoxSeat(profile: agent, command: claude)?.agent == "claude")
        let mac = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "dev", guest: .macOS)))
        #expect(microVMBoxSeat(profile: mac, command: claude) == nil)
    }

    /// gh in the box reaches the gateway through the VM's relay: the seat
    /// names the gateway port, only when it is relayed too.
    @Test func aBoxSeatNamesTheGatewayPortForGh() throws {
        let profile = MicroVMProfile(workspacePath: "/Users/ada/app", options: try #require(MicroVMLaunchOptions(image: Self.agentImage)))
        let claude = try #require(IsolatedCommand(executable: "/usr/local/bin/claude", arguments: []))
        let spawn = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [41000, 41001],
            forwardedNames: [], nonce: "n", command: claude, gatewayPort: 41001)
        let flag = try #require(spawn.arguments.firstIndex(of: "--gateway-port"))
        #expect(spawn.arguments[flag + 1] == "41001")
        let unrelayed = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: profile, stateRoot: "/s", relayPorts: [41000],
            forwardedNames: [], nonce: "n", command: claude, gatewayPort: 41001)
        #expect(unrelayed.arguments.contains("--gateway-port") == false)
        let alpine = MicroVMProfile(workspacePath: "/w", options: try #require(MicroVMLaunchOptions(image: "alpine:3.20")))
        let oneShot = microVMSpawnCommand(
            helper: "/opt/rv/rv-microvm", claim: nil, profile: alpine, stateRoot: "/s", relayPorts: [41001],
            forwardedNames: [], nonce: "n", command: claude, gatewayPort: 41001)
        #expect(oneShot.arguments.contains("--gateway-port") == false)
    }
}
