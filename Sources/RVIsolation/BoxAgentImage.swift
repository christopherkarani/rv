import Foundation

/// rv's agent image: the Linux guest an agent runs in when it is boxed in a
/// micro-VM (plan piece 1.1). One image for every agent, built for arm64 and
/// x86-64 from `Packages/rv-microvm/image/` (`Containerfile`, `build.sh`).
///
/// ``current`` must equal `Packages/rv-microvm/image/agent-image.json`, the
/// file the build reads (`BoxAgentImageTests` decodes it and compares). Bump
/// both in one commit. A release pushes the image, then pins its
/// manifest-list digest in both places; until then ``reference`` names the
/// version tag.
///
/// A Mac pulls the image and unpacks it. A Linux host downloads it as one
/// read-only file, with the guest's kernel (``linux``), which a release
/// makes from the pinned digest (`build-linux.sh`).
public struct BoxAgentImage: Sendable, Equatable, Codable {
    /// One published file, pinned.
    public struct Download: Sendable, Equatable, Codable {
        public let url: String
        /// 64 lowercase hex digits.
        public let sha256: String
        public let bytes: Int64

        public init(url: String, sha256: String, bytes: Int64) {
            self.url = url
            self.sha256 = sha256
            self.bytes = bytes
        }
    }

    /// What a Linux host of one architecture boots.
    public struct LinuxFiles: Sendable, Equatable, Codable {
        /// The image as one EROFS file.
        public let root: Download
        /// The guest's kernel.
        public let kernel: Download

        public init(root: Download, kernel: Download) {
            self.root = root
            self.kernel = kernel
        }
    }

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

    /// A toolchain the box attaches read-only for some projects only, so
    /// people who never need it never download it: today Swift, for a
    /// folder with a top-level `Package.swift`. Its own image, `FROM
    /// scratch` with `usr/` at its root (`addons/<name>/Containerfile`),
    /// unpacked by `rv-microvm prepare` like the agent image.
    public struct Addon: Sendable, Equatable, Codable {
        /// Lowercase name: the row's word and the build's folder.
        public let name: String
        /// Toolchain version, also the image tag.
        public let version: String
        /// The image the build takes the toolchain from, pinned by digest.
        public let source: String
        public let repository: String
        /// Manifest-list digest once a release pinned one, else nil.
        public let digest: String?
        /// Where the box mounts it, read-only.
        public let guestMount: String
        /// Box memory when attached (building needs more than the default).
        public let memoryMiB: Int
        /// A file at the top of the project that asks for it.
        public let marker: String
        /// The add-on as one EROFS file, by host architecture (`x86_64`,
        /// `aarch64`). Empty until a release published it.
        public let linux: [String: Download]

        public init(
            name: String, version: String, source: String, repository: String, digest: String?,
            guestMount: String, memoryMiB: Int, marker: String, linux: [String: Download] = [:]
        ) {
            self.name = name
            self.version = version
            self.source = source
            self.repository = repository
            self.digest = digest
            self.guestMount = guestMount
            self.memoryMiB = memoryMiB
            self.marker = marker
            self.linux = linux
        }

        private enum CodingKeys: String, CodingKey {
            case name, version, source, repository, digest, guestMount, memoryMiB, marker, linux
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                name: try c.decode(String.self, forKey: .name),
                version: try c.decode(String.self, forKey: .version),
                source: try c.decode(String.self, forKey: .source),
                repository: try c.decode(String.self, forKey: .repository),
                digest: try c.decodeIfPresent(String.self, forKey: .digest),
                guestMount: try c.decode(String.self, forKey: .guestMount),
                memoryMiB: try c.decode(Int.self, forKey: .memoryMiB),
                marker: try c.decode(String.self, forKey: .marker),
                linux: try c.decodeIfPresent([String: Download].self, forKey: .linux) ?? [:]
            )
        }

        /// By digest once pinned, otherwise by version tag.
        public var reference: String {
            if let digest { return "\(repository)@\(digest)" }
            return "\(repository):\(version)"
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
    /// Optional toolchains (``Addon``). Absent in an older manifest.
    public let addons: [Addon]
    /// By host architecture (`x86_64`, `aarch64`). Empty until a release
    /// published them: no box starts on Linux from this image before that.
    public let linux: [String: LinuxFiles]

    public init(
        schema: Int, name: String, version: String, repository: String, digest: String?,
        platforms: [String], base: String, user: String, home: String,
        agents: [Agent], tools: [String], addons: [Addon] = [], linux: [String: LinuxFiles] = [:]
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
        self.addons = addons
        self.linux = linux
    }

    private enum CodingKeys: String, CodingKey {
        case schema, name, version, repository, digest, platforms, base, user, home, agents, tools, addons, linux
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            schema: try c.decode(Int.self, forKey: .schema),
            name: try c.decode(String.self, forKey: .name),
            version: try c.decode(String.self, forKey: .version),
            repository: try c.decode(String.self, forKey: .repository),
            digest: try c.decodeIfPresent(String.self, forKey: .digest),
            platforms: try c.decode([String].self, forKey: .platforms),
            base: try c.decode(String.self, forKey: .base),
            user: try c.decode(String.self, forKey: .user),
            home: try c.decode(String.self, forKey: .home),
            agents: try c.decode([Agent].self, forKey: .agents),
            tools: try c.decode([String].self, forKey: .tools),
            addons: try c.decodeIfPresent([Addon].self, forKey: .addons) ?? [],
            linux: try c.decodeIfPresent([String: LinuxFiles].self, forKey: .linux) ?? [:]
        )
    }

    /// The add-on named `name`, or nil.
    public func addon(_ name: String) -> Addon? { addons.first { $0.name == name } }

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
        version: "2026.12.2",
        repository: "ghcr.io/christopherkarani/rv-agent",
        digest: "sha256:5b94139d6800cc37160fdfd8520917f01b31a58465c82b9d41f2f5eee17b6373",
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
            "less", "libcurl4-openssl-dev", "libedit-dev", "libncurses-dev", "libpam0g-dev", "libsqlite3-dev",
            "libxml2-dev", "node", "npm", "pkg-config", "procps", "python3", "python3-pip", "python3-venv",
            "ripgrep", "tzdata", "unzip", "util-linux", "uuid-dev", "xz-utils",
        ],
        addons: [
            Addon(
                name: "swift", version: "6.4.4",
                source: "docker.io/library/swift:6.4.4-bookworm@sha256:37ae0d69ba39e61cd452d1ec0f0767bbf79885a3a2049c7bb9cd81ada3831b5a",
                repository: "ghcr.io/christopherkarani/rv-agent-swift", digest: "sha256:911ee2b5e92590da4c4d5becf43678cf69d43a5d2d5670ddc2fe24f6641fe355",
                guestMount: "/opt/rv/swift", memoryMiB: 4096, marker: "Package.swift"),
        ],
        linux: [
            "x86_64": LinuxFiles(
                root: Download(
                    url: "https://github.com/christopherkarani/rv/releases/download/agent-image-2026.12.2/rv-agent-2026.12.2-x86_64.erofs",
                    sha256: "110a3cc16667d03f7a0a51259c026759bd5b1c3937cf0bf156049d87d26d599f", bytes: 1_577_472_000),
                kernel: Download(
                    url: "https://github.com/christopherkarani/rv/releases/download/agent-image-2026.12.2/rv-guest-kernel-6.18.35-197-x86_64",
                    sha256: "43701715ae2885f936bbe5c66a2de7c14dc51de7d19412d04833e4bbcf205bd0", bytes: 40_855_000)),
            "aarch64": LinuxFiles(
                root: Download(
                    url: "https://github.com/christopherkarani/rv/releases/download/agent-image-2026.12.2/rv-agent-2026.12.2-aarch64.erofs",
                    sha256: "6d5de9b0b6b92c38d092326696d0d084a575c26b3785a4564fc183bd369cf97d", bytes: 1_251_872_768),
                kernel: Download(
                    url: "https://github.com/christopherkarani/rv/releases/download/agent-image-2026.12.2/rv-guest-kernel-6.18.35-197-debug-aarch64",
                    sha256: "fb2cfb79eb1ae19447a85d75682d7fa5cfec97e24beb2609a492b806e8072c8d", bytes: 30_423_552)),
        ]
    )
}
