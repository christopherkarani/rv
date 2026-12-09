/// An operator-authored resource grant. Names describe UI choices only; they
/// never select authority from the executable basename or a detected agent.
public struct RuntimeResourceProfile: Codable, Sendable, Equatable {
    public struct Credential: Codable, Sendable, Equatable {
        public var source: String
        public var destination: String
        /// Agent hook names this credential stages for. Nil means every
        /// launch; otherwise only launches whose hook name matches.
        /// Hook-less launches (shells) stage only unfiltered credentials,
        /// so agent secrets never land in a plain shell. An empty list
        /// normalizes to nil, so the two spellings never diverge.
        public var agents: [String]?

        public init(source: String, destination: String, agents: [String]? = nil) {
            self.source = source
            self.destination = destination
            self.agents = agents.flatMap { $0.isEmpty ? nil : $0 }
        }

        private enum CodingKeys: String, CodingKey {
            case source, destination, agents
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            source = try container.decode(String.self, forKey: .source)
            destination = try container.decode(String.self, forKey: .destination)
            let agents = try container.decodeIfPresent([String].self, forKey: .agents)
            self.agents = agents.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    /// The single validated value source for an `Environment` entry.
    /// Exactly one of `hostVariable` / `literalValue` must be set; entries
    /// resolving to nil are rejected by the store and skipped by the
    /// supervisor, so no consumer silently prefers one over the other.
    public enum EnvironmentSource: Sendable, Equatable {
        case hostVariable(String)
        case literal(String)
    }

    public struct Environment: Codable, Sendable, Equatable {
        public var name: String
        /// Name of a variable in the trusted host's environment.
        public var hostVariable: String?
        /// Explicit non-secret constant, such as a gateway placeholder or
        /// a tool self-update disable flag.
        public var literalValue: String?

        public init(name: String, hostVariable: String) {
            self.name = name
            self.hostVariable = hostVariable
            self.literalValue = nil
        }

        public init(name: String, literalValue: String) {
            self.name = name
            self.hostVariable = nil
            self.literalValue = literalValue
        }

        /// Validated factory: the entry's one value source, or nil when
        /// both or neither is set. Content checks stay with the caller.
        public var resolvedSource: EnvironmentSource? {
            switch (hostVariable, literalValue) {
            case (let variable?, nil):
                return .hostVariable(variable)
            case (nil, let literal?):
                return .literal(literal)
            case (nil, nil), (_?, _?):
                return nil
            }
        }
    }

    public struct ExecutableLink: Codable, Sendable, Equatable {
        public var name: String
        public var target: String

        public init(name: String, target: String) {
            self.name = name
            self.target = target
        }
    }

    /// A host-keychain secret the unsandboxed host reads at launch and
    /// injects as one environment variable. The sandbox never touches
    /// the keychain. `field` selects a string from a JSON secret;
    /// without it the whole secret must decode as UTF-8 text.
    public struct KeychainEntry: Codable, Sendable, Equatable {
        public var service: String
        public var account: String
        public var field: String?
        public var env: String
        /// Agent hook names this entry injects for. Nil means every
        /// launch; otherwise only launches whose agent tag matches. An
        /// empty list normalizes to nil, so the two spellings never diverge.
        public var agents: [String]?

        public init(
            service: String, account: String, field: String? = nil,
            env: String, agents: [String]? = nil
        ) {
            self.service = service
            self.account = account
            self.field = field
            self.env = env
            self.agents = agents.flatMap { $0.isEmpty ? nil : $0 }
        }

        private enum CodingKeys: String, CodingKey {
            case service, account, field, env, agents
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            service = try container.decode(String.self, forKey: .service)
            account = try container.decode(String.self, forKey: .account)
            field = try container.decodeIfPresent(String.self, forKey: .field)
            env = try container.decode(String.self, forKey: .env)
            let agents = try container.decodeIfPresent([String].self, forKey: .agents)
            self.agents = agents.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    public var id: String
    /// Canonical original project paths. Empty means no project is eligible.
    public var projects: [String]
    /// Agent launcher ids this profile serves (e.g. "muse", "codex").
    /// Empty means legacy behavior: serves entries matching its executableLink names.
    public var agents: [String]
    public var executableLinks: [ExecutableLink]
    public var readFiles: [String]
    public var readTrees: [String]
    public var writeTrees: [String]
    public var credentials: [Credential]
    public var environment: [Environment]
    public var keychain: [KeychainEntry]
    /// Names of entries in `~/.config/rv/secrets.json` this profile stages.
    /// Gateway-delivered secrets reach the cage only as placeholders.
    public var secrets: [String]
    /// Who wrote this profile, when not the user: ``managedByRV`` marks one
    /// rv's box front door made, whose rv-held secrets rv keeps current.
    /// Nil (the user's own) is only ever added to.
    public var managedBy: String?

    /// ``managedBy`` for a profile rv's box front door made.
    public static let managedByRV = "rv-box"

    public init(
        id: String,
        projects: [String],
        agents: [String] = [],
        executableLinks: [ExecutableLink] = [],
        readFiles: [String] = [],
        readTrees: [String] = [],
        writeTrees: [String] = [],
        credentials: [Credential] = [],
        environment: [Environment] = [],
        keychain: [KeychainEntry] = [],
        secrets: [String] = [],
        managedBy: String? = nil
    ) {
        self.id = id
        self.projects = projects
        self.agents = agents
        self.executableLinks = executableLinks
        self.readFiles = readFiles
        self.readTrees = readTrees
        self.writeTrees = writeTrees
        self.credentials = credentials
        self.environment = environment
        self.keychain = keychain
        self.secrets = secrets
        self.managedBy = managedBy
    }

    private enum CodingKeys: String, CodingKey {
        case id, projects, agents, executableLinks, readFiles, readTrees
        case writeTrees, credentials, environment, keychain, secrets, managedBy
    }

    /// Backward compatible: documents written before `agents` existed decode
    /// with an empty mark list, preserving legacy link-name behavior.
    /// Documents written before `keychain` decode with no keychain entries.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        projects = try container.decode([String].self, forKey: .projects)
        agents = try container.decodeIfPresent([String].self, forKey: .agents) ?? []
        executableLinks = try container.decode([ExecutableLink].self, forKey: .executableLinks)
        readFiles = try container.decode([String].self, forKey: .readFiles)
        readTrees = try container.decode([String].self, forKey: .readTrees)
        writeTrees = try container.decode([String].self, forKey: .writeTrees)
        credentials = try container.decode([Credential].self, forKey: .credentials)
        environment = try container.decode([Environment].self, forKey: .environment)
        keychain = try container.decodeIfPresent([KeychainEntry].self, forKey: .keychain) ?? []
        secrets = try container.decodeIfPresent([String].self, forKey: .secrets) ?? []
        managedBy = try container.decodeIfPresent(String.self, forKey: .managedBy)
    }
}

/// Fallback launcher agent ids, offered as direct host-PATH rows when no
/// policy entry covers them. Profile `agents` marks accept any identifier;
/// marked names derive their own rows, so new agents never need source edits.
public enum RuntimeAgentEntries {
    public static let known: [String] = ["claude", "codex", "opencode", "muse"]
}

public struct RuntimeResourcePolicy: Codable, Sendable, Equatable {
    public var version: Int
    public var profiles: [RuntimeResourceProfile]
    /// Operator-declared default shell profile id. The TUI attaches it to
    /// the auto-opened shell; the host still requires every launch to
    /// name its profile explicitly and never consults this field.
    public var defaultProfile: String?
    /// Machine-wide caps for every caged runtime. Nil takes the defaults.
    public var limits: RuntimeProcessLimits?

    public init(
        version: Int = 1,
        profiles: [RuntimeResourceProfile] = [],
        defaultProfile: String? = nil,
        limits: RuntimeProcessLimits? = nil
    ) {
        self.version = version
        self.profiles = profiles
        self.defaultProfile = defaultProfile
        self.limits = limits
    }

    private enum CodingKeys: String, CodingKey {
        case version, profiles, defaultProfile, limits
    }

    /// Backward compatible: documents written before `defaultProfile` existed
    /// decode with no default, preserving today's behavior exactly.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        profiles = try container.decode([RuntimeResourceProfile].self, forKey: .profiles)
        defaultProfile = try container.decodeIfPresent(String.self, forKey: .defaultProfile)
        limits = try container.decodeIfPresent(RuntimeProcessLimits.self, forKey: .limits)
    }

    public static let empty = RuntimeResourcePolicy()

    public func profile(id: String, project: String) -> RuntimeResourceProfile? {
        profiles.first { $0.id == id && $0.projects.contains(project) }
    }
}
