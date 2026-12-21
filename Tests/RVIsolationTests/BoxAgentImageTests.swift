import Foundation
import Testing
import RVDomain
@testable import RVIsolation

/// Plan piece 1.1: the image manifest the host reads equals the file the
/// image build reads.
@Suite("Box agent image")
struct BoxAgentImageTests {
    static var manifestURL: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Packages/rv-microvm/image/agent-image.json")
    }

    @Test func swiftManifestEqualsTheBuildManifest() throws {
        let data = try Data(contentsOf: Self.manifestURL)
        let decoded = try JSONDecoder().decode(BoxAgentImage.self, from: data)
        #expect(decoded == BoxAgentImage.current)
    }

    @Test func imageCoversTheFiveAgentsOnBothArchitectures() {
        let image = BoxAgentImage.current
        #expect(Set(image.agents.map(\.command)) == ["claude", "codex", "agy", "opencode", "pi"])
        #expect(Set(image.platforms) == ["linux/arm64", "linux/amd64"])
        for tool in ["git", "gh", "node", "python3", "build-essential"] {
            #expect(image.tools.contains(tool), "missing \(tool)")
        }
    }

    @Test func agentsLiveAtAbsoluteGuestPaths() {
        for agent in BoxAgentImage.current.agents {
            #expect(IsolatedCommand(executable: agent.guestPath) != nil, "\(agent.command)")
            #expect(agent.guestPath.hasSuffix("/\(agent.command)"))
            #expect(agent.source.hasPrefix("npm:") || agent.source.hasPrefix("script:https://"))
        }
    }

    @Test func pinnedVersionsAreExactOrRecorded() {
        for agent in BoxAgentImage.current.agents {
            let exact = agent.version.split(separator: ".").count == 3
                && agent.version.allSatisfy { $0.isNumber || $0 == "." }
            #expect(exact || (agent.version == "recorded" && agent.source.hasPrefix("script:")), "\(agent.command)")
        }
    }

    @Test func baseImageIsDigestPinned() throws {
        let base = BoxAgentImage.current.base
        let vm = try #require(WorkspaceLaunchVM(image: base, guestExecutable: "/bin/sh"))
        #expect(vm.isDigestPinned)
    }

    @Test func referenceUsesTheDigestOnceARelasePinsIt() {
        let image = BoxAgentImage.current
        #expect(image.reference == (image.digest.map { "\(image.repository)@\($0)" } ?? "\(image.repository):\(image.version)"))
        let pinned = BoxAgentImage(
            schema: 1, name: "n", version: "1", repository: "r.io/a", digest: "sha256:" + String(repeating: "f", count: 64),
            platforms: [], base: "b", user: "u", home: "/h", agents: [], tools: [])
        #expect(pinned.reference == "r.io/a@sha256:" + String(repeating: "f", count: 64))
        #expect(MicroVMLaunchOptions(image: image.reference) != nil)
    }

    @Test func piIsPinnedFromNpmAtTheVersionTheBuildInstalls() throws {
        let pi = try #require(BoxAgentImage.current.agents.first { $0.command == "pi" })
        #expect(pi.source == "npm:@earendil-works/pi-coding-agent")
        #expect(pi.version == "1.10.0")
        #expect(pi.guestPath == "/usr/local/bin/pi")
        #expect(BoxAgentLogin(agentName: pi.command) == .pi)
    }

    /// The Containerfile installs Pi from the build argument build.sh
    /// fills from the manifest, checks node first, and records Pi's
    /// version in /etc/rv/agent-image.
    @Test func containerfileInstallsPiFromTheManifestVersion() throws {
        let folder = Self.manifestURL.deletingLastPathComponent()
        let containerfile = try String(contentsOf: folder.appendingPathComponent("Containerfile"), encoding: .utf8)
        let build = try String(contentsOf: folder.appendingPathComponent("build.sh"), encoding: .utf8)
        #expect(containerfile.contains("ARG PI_VERSION"))
        #expect(containerfile.contains("\"@earendil-works/pi-coding-agent@${PI_VERSION}\""))
        #expect(containerfile.contains("pi --version"))
        #expect(containerfile.contains("echo \"pi=$("))
        #expect(containerfile.contains("22.19"))
        #expect(build.contains("--build-arg \"PI_VERSION=$(agent_version pi)\""))
    }

    @Test func agentLookupUsesTheProgramName() {
        let image = BoxAgentImage.current
        #expect(image.agent(forHostExecutable: "/Users/me/.local/bin/claude")?.command == "claude")
        #expect(image.agent(forHostExecutable: "/opt/homebrew/bin/codex")?.command == "codex")
        #expect(image.agent(forHostExecutable: "/usr/bin/claude-wrapper") == nil)
        #expect(image.agent(forHostExecutable: "") == nil)
    }
}
