/// Whether evaluation can load typed policy for one (config dir,
/// workspace), and which documents it loads. Produced by running the load
/// evaluation runs (`PolicyWorkspace.loadStatus`), in rvd for
/// `rv policy status`.
///
/// rvd re-reads `policy.toml` and `ceiling.toml` on every evaluation; it
/// holds no policy cache. `loaded` means the next evaluation sees these
/// documents. `failed` means every evaluation denies with
/// `typed-rules-invalid` until the file is fixed. rv never falls back to an
/// earlier policy: a last-good fallback would let a policy the owner
/// replaced keep allowing.
public struct PolicyLoadStatus: Sendable, Equatable, Codable {
    public enum State: String, Sendable, Equatable, Codable {
        case loaded
        case failed
    }

    /// The load step that threw. Load stops at the first failure, as
    /// evaluation does.
    public enum Failure: String, Sendable, Equatable, Codable {
        /// Machine `policy.toml` cannot be read or parsed.
        case machineInvalid = "machine-invalid"
        /// Repo `.rv/policy.toml` cannot be read or parsed.
        case repoInvalid = "repo-invalid"
        /// `ceiling.toml` exists but cannot be read or parsed.
        case ceilingInvalid = "ceiling-invalid"
    }

    /// Why the failing step's file was refused. A fixed set, never file
    /// content or a free-text error.
    public enum Problem: String, Sendable, Equatable, Codable, Error {
        /// A FIFO, device, directory or other non-regular file: never
        /// read, so it cannot block evaluation.
        case notRegularFile = "not-regular-file"
        /// A symlink where none is followed (`ceiling.toml`).
        case symlink
        /// Past the size cap (1 MiB per layer, 256 KiB for the ceiling).
        case tooLarge = "too-large"
        case notUTF8 = "not-utf8"
        /// Open or read failed (permissions, I/O).
        case unreadable
        /// Read, but not a valid document.
        case unparseable
    }

    /// One loaded layer document.
    public struct Layer: Sendable, Equatable, Codable {
        /// `PolicyRevisionIdentity.hash` of the document; a revision log
        /// entry with this hash is the revision being enforced. A missing
        /// file loads as the empty document and hashes as one.
        public var hash: String
        public var ruleCount: Int
        /// A deny or ask rule in the layer is weaker than the owner's
        /// ceiling (a hand edit past the save gate). It still loads: the
        /// ceiling's verdict wins at evaluation.
        public var exceedsCeiling: Bool

        public init(hash: String, ruleCount: Int, exceedsCeiling: Bool) {
            self.hash = hash
            self.ruleCount = ruleCount
            self.exceedsCeiling = exceedsCeiling
        }
    }

    /// What the load did. A loaded status carries its layers; a failed one
    /// carries the step that threw and why. "Loaded, with a failure" and
    /// "failed, with layers" do not exist.
    public enum Outcome: Sendable, Equatable {
        case loaded(Loaded)
        /// The step that threw, and why its file was refused when rv
        /// could say (a fixed set, never file content).
        case failed(Failure, Problem?)
    }

    /// The documents a successful load reads.
    public struct Loaded: Sendable, Equatable {
        /// Nil without a machine config directory (no HOME).
        public var machine: Layer?
        /// Nil without a workspace.
        public var repo: Layer?
        /// Rules in `ceiling.toml`; nil when there is none.
        public var ceilingRuleCount: Int?
        /// Merged typed rules evaluation enforces.
        public var effectiveRuleCount: Int?

        public init(machine: Layer? = nil, repo: Layer? = nil, ceilingRuleCount: Int? = nil, effectiveRuleCount: Int? = nil) {
            self.machine = machine
            self.repo = repo
            self.ceilingRuleCount = ceilingRuleCount
            self.effectiveRuleCount = effectiveRuleCount
        }
    }

    public var outcome: Outcome
    /// The machine config directory this load read.
    public var configDirectory: String?
    /// The workspace whose `.rv/policy.toml` this load read.
    public var workspace: String?

    public init(_ outcome: Outcome, configDirectory: String? = nil, workspace: String? = nil) {
        self.outcome = outcome
        self.configDirectory = configDirectory
        self.workspace = workspace
    }

    public static func loaded(_ loaded: Loaded, configDirectory: String? = nil, workspace: String? = nil) -> Self {
        Self(.loaded(loaded), configDirectory: configDirectory, workspace: workspace)
    }

    public static func failed(
        _ failure: Failure, problem: Problem? = nil, configDirectory: String? = nil, workspace: String? = nil
    ) -> Self {
        Self(.failed(failure, problem), configDirectory: configDirectory, workspace: workspace)
    }

    // Read-only projections, for readers and the flat wire shape.

    public var state: State {
        if case .loaded = outcome { return .loaded }
        return .failed
    }

    public var failure: Failure? {
        if case .failed(let failure, _) = outcome { return failure }
        return nil
    }

    /// Why the failing step's file was refused; nil when loaded.
    public var problem: Problem? {
        if case .failed(_, let problem) = outcome { return problem }
        return nil
    }

    private var loadedLayers: Loaded? {
        if case .loaded(let loaded) = outcome { return loaded }
        return nil
    }

    public var machine: Layer? { loadedLayers?.machine }
    public var repo: Layer? { loadedLayers?.repo }
    public var ceilingRuleCount: Int? { loadedLayers?.ceilingRuleCount }
    public var effectiveRuleCount: Int? { loadedLayers?.effectiveRuleCount }

    // The wire stays the flat object it always was (`rv.ipc.v1`, SDK
    // vectors). A failed status with no failure step is refused, not
    // guessed; layer fields on a failed status are ignored.
    enum CodingKeys: String, CodingKey {
        case state, failure, problem, machine, repo, ceilingRuleCount, effectiveRuleCount, configDirectory, workspace
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        configDirectory = try container.decodeIfPresent(String.self, forKey: .configDirectory)
        workspace = try container.decodeIfPresent(String.self, forKey: .workspace)
        switch try container.decode(State.self, forKey: .state) {
        case .loaded:
            outcome = .loaded(Loaded(
                machine: try container.decodeIfPresent(Layer.self, forKey: .machine),
                repo: try container.decodeIfPresent(Layer.self, forKey: .repo),
                ceilingRuleCount: try container.decodeIfPresent(Int.self, forKey: .ceilingRuleCount),
                effectiveRuleCount: try container.decodeIfPresent(Int.self, forKey: .effectiveRuleCount)))
        case .failed:
            guard let failure = try container.decodeIfPresent(Failure.self, forKey: .failure) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .failure, in: container, debugDescription: "a failed policy load names the step that failed")
            }
            outcome = .failed(failure, try container.decodeIfPresent(Problem.self, forKey: .problem))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state, forKey: .state)
        try container.encodeIfPresent(failure, forKey: .failure)
        try container.encodeIfPresent(problem, forKey: .problem)
        try container.encodeIfPresent(machine, forKey: .machine)
        try container.encodeIfPresent(repo, forKey: .repo)
        try container.encodeIfPresent(ceilingRuleCount, forKey: .ceilingRuleCount)
        try container.encodeIfPresent(effectiveRuleCount, forKey: .effectiveRuleCount)
        try container.encodeIfPresent(configDirectory, forKey: .configDirectory)
        try container.encodeIfPresent(workspace, forKey: .workspace)
    }
}
