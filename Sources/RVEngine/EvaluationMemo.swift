import RVDomain

/// The answers one hook check has already derived, so each parse and scan
/// runs once per call however many guards ask for it.
///
/// One check asks the same questions many times: the pack pass, the alias
/// gate and the semantic stage each want the command's matching view, its
/// alias expansions and its unwrap; the secret fold and the commit check's
/// switch scan the same text; and the shell door runs the whole door twice
/// (typed pass, then the alias-resolution pass), which differ only in how
/// secret-path candidates resolve. Every entry here is a pure function of
/// its key, so a remembered answer is exactly the one a fresh derivation
/// gives.
///
/// A memo belongs to one set of packs: create it at the door and pass it
/// down `inout`. Entries that hold per-call facts (filesystem or git probes,
/// resolution I/O, exemptions, the pattern budget) are never memoized; the
/// steps that read them run every time, so a memo may also be reused for a
/// later call with the same packs (the service's `EvaluationMemoCache`).
public struct EvaluationMemo: Sendable {
    /// False recomputes every step: the reference path the equivalence
    /// tests compare the memoized door against.
    public let isEnabled: Bool

    var strippedComments: [String: String?] = [:]
    var matchingViews: [String: MatchingView] = [:]
    var secretScanViews: [String: MatchingView] = [:]
    var segmentLists: [String: [String]] = [:]
    var aliasExpansions: [String: AliasExpansion] = [:]
    var unwraps: [UnwrapKey: UnwrapOutcome] = [:]
    var scanWeakened: [String: Bool] = [:]
    var policyWeakened: [String: Bool] = [:]
    var secretService: [String: Bool] = [:]
    var secretStoreRead: [String: Bool] = [:]
    var pagerValues: [String: [String]] = [:]
    var packScans: [PackScanKey: PackScan] = [:]
    var secretSpellings: [SpellingKey: SecretSpellingScan] = [:]
    var analyses: [AnalysisEntry] = []
    var applied: [ApplyEntry] = []

    /// Analysis and apply entries are keyed by probe worlds, which a memo
    /// kept across calls (`EvaluationMemoCache`) may see change; the newest few stay.
    static let worldEntryCap = 8

    public init(enabled: Bool = true) {
        isEnabled = enabled
    }

    /// `table[key]`, derived by `make` the first time it is asked.
    mutating func remember<Key: Hashable, Value>(
        _ table: WritableKeyPath<EvaluationMemo, [Key: Value]>, _ key: Key, _ make: () -> Value
    ) -> Value {
        guard isEnabled else { return make() }
        if let known = self[keyPath: table][key] { return known }
        let made = make()
        self[keyPath: table][key] = made
        return made
    }

    mutating func matchingView(_ command: String) -> MatchingView {
        remember(\.matchingViews, command) { Normalize.matchingView(of: command) }
    }

    mutating func matchingView(_ command: ShellCommand) -> MatchingView {
        matchingView(command.rawValue)
    }

    mutating func secretScanView(_ command: ShellCommand) -> MatchingView {
        remember(\.secretScanViews, command.rawValue) { Normalize.secretScanView(of: command) }
    }

    mutating func segments(of view: String) -> [String] {
        remember(\.segmentLists, view) { splitSegments(view) }
    }

    mutating func aliasExpansion(_ command: String) -> AliasExpansion {
        remember(\.aliasExpansions, command) { expandAliases(command) }
    }

    mutating func unwrap(_ command: ShellCommand, workingDirectory: WorkingDirectory?) -> UnwrapOutcome {
        remember(\.unwraps, UnwrapKey(command: command.rawValue, workingDirectory: workingDirectory)) {
            unwrapCommand(command, workingDirectory: workingDirectory)
        }
    }

    /// `SecretsScanGuard.weakensScan` as the engine asks it: no probes,
    /// writes inside `.git` left to the protected-path rule.
    mutating func weakensScan(_ command: ShellCommand) -> Bool {
        remember(\.scanWeakened, command.rawValue) {
            SecretsScanGuard.weakensScan(command, leavingGitInternals: true)
        }
    }

    mutating func weakensPolicy(_ command: ShellCommand) -> Bool {
        remember(\.policyWeakened, command.rawValue) { SelfProtectionGuard.weakensPolicy(command) }
    }

    mutating func touchesSecretService(_ command: ShellCommand) -> Bool {
        remember(\.secretService, command.rawValue) { SecretServiceGuard.touchesSecretService(command) }
    }

    mutating func readsSecretStore(_ command: ShellCommand) -> Bool {
        remember(\.secretStoreRead, command.rawValue) { SecretStoreReadGuard.readsStore(command) }
    }

    mutating func analysis(
        unwrapped: UnwrapOutcome, gitWorld: GitAnalysisWorld, filesystemWorld: FilesystemAnalysisWorld
    ) -> SemanticAnalysis {
        let key = AnalysisEntry.Key(unwrapped: unwrapped, gitWorld: gitWorld, filesystemWorld: filesystemWorld)
        guard isEnabled else { return analyzeSemantics(unwrapped: unwrapped, gitWorld: gitWorld, filesystemWorld: filesystemWorld) }
        if let known = analyses.first(where: { $0.key == key }) { return known.value }
        let made = analyzeSemantics(unwrapped: unwrapped, gitWorld: gitWorld, filesystemWorld: filesystemWorld)
        analyses.append(AnalysisEntry(key: key, value: made))
        if analyses.count > Self.worldEntryCap { analyses.removeFirst() }
        return made
    }

    mutating func applying(_ key: ApplyEntry.Key) -> EvaluationResult {
        func make() -> EvaluationResult {
            applySemantics(
                pack: key.pack, analysis: key.analysis, command: key.command, gitWorld: key.gitWorld,
                filesystemWorld: key.filesystemWorld, enabledPacks: key.enabledPacks, policy: key.policy
            )
        }
        guard isEnabled else { return make() }
        if let known = applied.first(where: { $0.key == key }) { return known.value }
        let made = make()
        applied.append(ApplyEntry(key: key, value: made))
        if applied.count > Self.worldEntryCap { applied.removeFirst() }
        return made
    }
}

struct UnwrapKey: Hashable, Sendable {
    var command: String
    var workingDirectory: WorkingDirectory?
}

/// The pack pass's request facts: the scan reads nothing else of the request.
struct PackScanKey: Hashable, Sendable {
    var command: String
    var enabledPacks: [PackID]
    var maxPatternAttempts: Int?
}

/// What the pack pass found before any secret-path fold: the fold reads the
/// decider (exemptions, resolution), so it runs on every pass.
enum PackScan: Sendable {
    /// No pack scan ran: empty, oversize, or core packs missing.
    case settled(EvaluationResult)
    case quickRejected(MatchingView)
    /// A pack deny or indeterminate, with its matching view attached, and
    /// whether the pattern budget cut an earlier search short (another rule
    /// might have stopped it first with more budget).
    case terminal(EvaluationResult, singleSegment: Bool, exhausted: Bool)
    /// The full view's allow (hit, safe, plain), and whether the pattern budget
    /// cut a search short.
    case open(EvaluationResult, exhausted: Bool)

    /// Whether the scan is a function of its key alone: a search the
    /// pattern budget cut short, or any indeterminate, depends on what this
    /// call had left (work shared with earlier passes, the wall ceiling) and
    /// is never remembered.
    var isPure: Bool {
        switch self {
        case .settled(let result):
            if case .indeterminate = result.decision { return false }
            return true
        case .terminal(let result, _, let exhausted):
            if exhausted { return false }
            if case .indeterminate = result.decision { return false }
            return true
        case .quickRejected:
            return true
        case .open(_, let exhausted):
            return exhausted == false
        }
    }
}

/// A haystack's secret-path spellings in scan order, before resolution and
/// exemption (both per pass). Valid for the catalog it was derived from.
struct SecretSpellingScan: Sendable {
    var catalog: SecretPathCatalog
    var unmodelled: Bool
    var overflowed: Bool
    var spellings: [String]
}

struct SpellingKey: Hashable, Sendable {
    var haystack: String
    var includeMetadata: Bool
}

struct AnalysisEntry: Sendable {
    struct Key: Equatable {
        var unwrapped: UnwrapOutcome
        var gitWorld: GitAnalysisWorld
        var filesystemWorld: FilesystemAnalysisWorld
    }

    var key: Key
    var value: SemanticAnalysis
}

struct ApplyEntry: Sendable {
    struct Key: Equatable {
        var pack: EvaluationResult
        var analysis: SemanticAnalysis
        var command: ShellCommand
        var gitWorld: GitAnalysisWorld
        var filesystemWorld: FilesystemAnalysisWorld
        var enabledPacks: [PackID]
        var policy: EffectiveActionPolicy
    }

    var key: Key
    var value: EvaluationResult
}
