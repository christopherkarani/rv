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
        #expect(pi.version == "1.9.1")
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

    /// What a Linux host downloads instead of the image. Empty until the
    /// agent-image workflow published it.
    @Test func linuxFilesArePinnedHTTPSReleaseAssets() throws {
        let image = BoxAgentImage.current
        let published = image.linux.values.flatMap { [$0.root, $0.kernel] } + image.addons.flatMap { $0.linux.values }
        for file in published {
            #expect(file.url.hasPrefix("https://github.com/christopherkarani/rv/releases/download/agent-image-"))
            #expect(file.sha256.count == 64 && file.sha256.allSatisfy { $0.isHexDigit && $0.isUppercase == false })
            #expect(file.bytes > 0 && file.bytes < 2 << 30)
        }
        let table = Self.manifestURL.deletingLastPathComponent().appendingPathComponent("linux-assets.tsv")
        let kernels = try String(contentsOf: table, encoding: .utf8).split(separator: "\n")
            .map { $0.split(separator: "\t").map(String.init) }.filter { $0.count == 5 && $0[1] == "kernel" }
        #expect(Set(kernels.map { $0[0] }) == ["x86_64", "aarch64"])
        #expect(image.linux.isEmpty || image.linux.count == kernels.count)
        for (architecture, files) in image.linux {
            #expect(kernels.contains { $0[0] == architecture && $0[2] == files.kernel.sha256 }, "\(architecture)")
            #expect(files.root.url.hasSuffix("/rv-agent-\(image.version)-\(architecture).erofs"))
        }
    }

    @Test func linuxFilesAreReadFromTheManifestTheReleaseMakes() throws {
        let data = try Data(contentsOf: Self.manifestURL)
        var manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let file: [String: Any] = ["url": "https://example.com/f", "sha256": "ab", "bytes": 7]
        manifest["linux"] = ["x86_64": ["root": file, "kernel": file]]
        let decoded = try JSONDecoder().decode(BoxAgentImage.self, from: JSONSerialization.data(withJSONObject: manifest))
        let pinned = BoxAgentImage.Download(url: "https://example.com/f", sha256: "ab", bytes: 7)
        #expect(decoded.linux == ["x86_64": .init(root: pinned, kernel: pinned)])
    }

    @Test func agentLookupUsesTheProgramName() {
        let image = BoxAgentImage.current
        #expect(image.agent(forHostExecutable: "/Users/me/.local/bin/claude")?.command == "claude")
        #expect(image.agent(forHostExecutable: "/opt/homebrew/bin/codex")?.command == "codex")
        #expect(image.agent(forHostExecutable: "/usr/bin/claude-wrapper") == nil)
        #expect(image.agent(forHostExecutable: "") == nil)
    }
}
