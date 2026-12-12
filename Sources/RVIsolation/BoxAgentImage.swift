import Foundation
import RVDomain

/// rv's agent image: the Linux guest an agent runs in when it is boxed in a
/// micro-VM (plan piece 1.1). One image for every agent, built for arm64 and
/// x86-64 from `Packages/rv-microvm/image/` (`Containerfile`, `build.sh`).
///
/// ``current`` must equal `Packages/rv-microvm/image/agent-image.json`, the
/// file the build reads (`BoxAgentImageTests` decodes it and compares). Bump
/// both in one commit. A release pushes the image, then pins its
/// manifest-list digest in both places; until then ``reference`` names the
/// version tag.
public struct BoxAgentImage: Sendable, Equatable, Codable {
    /// One agent CLI baked into the image.
    public struct Agent: Sendable, Equatable, Codable {
        /// The program name: matched against the last path component of
        /// the host executable an agent definition names.
        public let command: String
        /// Where the build gets it: `npm:<package>` or `script:<url>`.
        public let source: String
        /// Exact version, or `recorded` when upstream offers no pin and the
        /// build writes what it installed to `/etc/rv/agent-image`.
        public let version: String
        /// Absolute path of the executable inside the image.
        public let guestPath: String

        public init(command: String, source: String, version: String, guestPath: String) {
            self.command = command
            self.source = source
            self.version = version
            self.guestPath = guestPath
        }
    }

    public let schema: Int
    public let name: String
    public let version: String
    public let repository: String
    /// Manifest-list digest (`sha256:<64 hex>`) of the published image, or
    /// nil before the release pins one.
    public let digest: String?
    public let platforms: [String]
    /// Base image, pinned by digest.
    public let base: String
    /// The guest user and its home. The home persists across runs (1.3).
    public let user: String
    public let home: String
    public let agents: [Agent]
    public let tools: [String]

    public init(
        schema: Int, name: String, version: String, repository: String, digest: String?,
        platforms: [String], base: String, user: String, home: String,
        agents: [Agent], tools: [String]
    ) {
        self.schema = schema
        self.name = name
        self.version = version
        self.repository = repository
        self.digest = digest
        self.platforms = platforms
        self.base = base
        self.user = user
        self.home = home
        self.agents = agents
        self.tools = tools
    }

    /// The reference the VM boots: by digest once a release pinned one,
    /// otherwise by version tag.
    public var reference: String {
        if let digest { return "\(repository)@\(digest)" }
        return "\(repository):\(version)"
    }

    /// The baked-in agent whose program name is the last path component of
    /// `hostExecutable` (`/opt/homebrew/bin/claude` → `claude`), or nil.
    public func agent(forHostExecutable hostExecutable: String) -> Agent? {
        guard let name = hostExecutable.split(separator: "/").last.map(String.init) else { return nil }
        return agents.first { $0.command == name }
    }

    /// The image this rv build boots. Equal to `agent-image.json`.
    public static let current = BoxAgentImage(
        schema: 1,
        name: "rv-agent",
        version: "2026.12.0",
        repository: "ghcr.io/christopherkarani/rv-agent",
        digest: "sha256:54c1790d266a3cc8da5bb5f996c51b6e334c905be5be3c8a59327fd093fc31d0",
        platforms: ["linux/arm64", "linux/amd64"],
        base: "docker.io/library/node:22-bookworm-slim@sha256:be979e5523c76fa4d5ca4ebd3099078f220aa47ec39c48ad5b5df9314debd6eb",
        user: "rv",
        home: "/home/rv",
        agents: [
            Agent(command: "claude", source: "npm:@anthropic-ai/claude-code", version: "2.1.332", guestPath: "/usr/local/bin/claude"),
            Agent(command: "codex", source: "npm:@openai/codex", version: "0.174.0", guestPath: "/usr/local/bin/codex"),
            Agent(command: "opencode", source: "npm:@opencode/cli", version: "2.5.1", guestPath: "/usr/local/bin/opencode"),
            Agent(command: "agy", source: "script:https://antigravity.google/cli/install.sh", version: "recorded", guestPath: "/usr/local/bin/agy"),
            Agent(command: "pi", source: "npm:@earendil-works/pi-coding-agent", version: "1.9.1", guestPath: "/usr/local/bin/pi"),
        ],
        tools: [
            "bash", "build-essential", "ca-certificates", "curl", "e2fsprogs", "file", "gh", "git", "jq",
            "less", "node", "npm", "procps", "python3", "python3-pip", "python3-venv", "ripgrep", "unzip",
            "util-linux", "xz-utils",
        ]
    )
}
