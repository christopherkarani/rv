import Foundation
import Testing
import RVDomain
@testable import RVIsolation

/// Plan piece 1.2: approved agent launches resolve a wall instead of being
/// refused a VM. Pure; runs on Linux.
@Suite("Box identity wall")
struct BoxIdentityWallTests {
    func profile(
        id: String = "claude",
        target: String = "/opt/homebrew/bin/claude",
        extraLinks: [RuntimeResourceProfile.ExecutableLink] = [],
        readTrees: [String] = [],
        environment: [RuntimeResourceProfile.Environment] = []
    ) -> RuntimeResourceProfile {
        RuntimeResourceProfile(
            id: "agent-profile", projects: ["/p"],
            executableLinks: [.init(name: id, target: target)] + extraLinks,
            readTrees: readTrees, environment: environment)
    }

    func resolve(
        _ kind: WorkspaceLaunchWallKind, named: Bool = true,
        executable: String = "/opt/homebrew/bin/claude",
        profile: RuntimeResourceProfile? = nil
    ) -> Result<BoxIdentityWallLaunch, BoxIdentityWallRefusal> {
        BoxIdentityWall.resolve(
            kind: kind, named: named, definitionID: "claude", hostExecutable: executable,
            arguments: ["--resume"], profile: profile ?? self.profile())
    }

    @Test func cageKeepsTheHostCommandAndProfile() throws {
        let launch = try resolve(.cage).get()
        #expect(launch.wall == .cage)
        #expect(launch.microVM == nil)
        #expect(launch.command == IsolatedCommand(executable: "/opt/homebrew/bin/claude", arguments: ["--resume"]))
        #expect(launch.profile == profile())
    }

    @Test func vmRunsTheImagesAgentWithDefaultSize() throws {
        let launch = try resolve(.linuxVM).get()
        let image = BoxAgentImage.current
        let vm = try #require(WorkspaceLaunchVM(image: image.reference, guestExecutable: "/usr/local/bin/claude"))
        #expect(launch.wall == .linuxVM(vm))
        #expect(launch.command == IsolatedCommand(executable: "/usr/local/bin/claude", arguments: ["--resume"]))
        #expect(launch.microVM == MicroVMLaunchOptions(image: image.reference, cpus: 2, memoryMiB: 2048))
        #expect(launch.microVM?.guest == .linux)
    }

    @Test func vmDropsOnlyTheAgentsOwnLink() throws {
        let env = RuntimeResourceProfile.Environment(name: "FOO", literalValue: "bar")
        let launch = try resolve(.linuxVM, profile: profile(environment: [env])).get()
        let guest = try #require(launch.profile)
        #expect(guest.executableLinks.isEmpty)
        #expect(guest.environment == [env])
        #expect(guest.grantsHostPaths == false)
    }

    @Test func everyAgentInTheImageResolves() throws {
        for agent in BoxAgentImage.current.agents {
            let launch = try BoxIdentityWall.resolve(
                kind: .linuxVM, named: true, definitionID: agent.command,
                hostExecutable: "/usr/local/bin/\(agent.command)", arguments: [],
                profile: profile(id: agent.command, target: "/usr/local/bin/\(agent.command)")
            ).get()
            #expect(launch.command.executable == agent.guestPath)
        }
    }

    @Test func customExecutablesStayInTheCage() {
        #expect(resolve(.linuxVM, named: false, profile: nil) == .failure(.customExecutableInVM))
        #expect((try? resolve(.cage, named: false).get()) != nil)
    }

    @Test func unknownAgentIsRefusedByName() {
        #expect(resolve(.linuxVM, executable: "/usr/bin/cursor-agent") == .failure(.agentNotInImage("cursor-agent")))
    }

    @Test func hostPathGrantsAreRefusedNotDropped() {
        #expect(resolve(.linuxVM, profile: profile(readTrees: ["/Users/me/.ssh"]))
            == .failure(.hostPathGrants(profile: "agent-profile")))
        let helper = RuntimeResourceProfile.ExecutableLink(name: "node", target: "/opt/homebrew/bin/node")
        #expect(resolve(.linuxVM, profile: profile(extraLinks: [helper]))
            == .failure(.hostPathGrants(profile: "agent-profile")))
    }

    @Test func invalidArgumentsAreACommandRefusal() {
        let bad = BoxIdentityWall.resolve(
            kind: .linuxVM, named: true, definitionID: "claude",
            hostExecutable: "/opt/homebrew/bin/claude", arguments: ["a\0b"], profile: profile())
        #expect(bad == .failure(.invalidCommand))
        let cage = BoxIdentityWall.resolve(
            kind: .cage, named: true, definitionID: "claude",
            hostExecutable: "relative", arguments: [], profile: profile())
        #expect(cage == .failure(.invalidCommand))
    }

    @Test func standardSizeIsTwoCPUsTwoGigabytes() {
        #expect(BoxVMSize.standard == BoxVMSize(cpus: 2, memoryMiB: 2048))
    }
}
