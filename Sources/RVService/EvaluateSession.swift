import RVDomain
import RVEngine
import RVPacks

public struct EvaluateSession: Sendable {
    public let corePacksReady: Bool

    private let snapshots: [PackSnapshot]
    private let compiled: CompiledPacks<ICUCompiledPattern>
    private let engine: ICUPatternEngine

    /// What a memoized pack scan read of this session (`EvaluationMemoCache`).
    var memoVersion: EvaluationMemoCache.PacksVersion {
        EvaluationMemoCache.PacksVersion(snapshots: snapshots, compiled: compiled.packs.map(\.snapshot.id))
    }

    /// Compile-set constructor. `nil` compiles day-one only (empty walk ∪ day-one),
    /// not process HOME. A non-nil list is compiled as given and is not unioned
    /// with day-one — pass walk lists through `PackCoverage` first.
    public init(
        snapshots: [PackSnapshot]? = nil,
        enabledPacks: [PackID]? = nil
    ) {
        if let enabledPacks {
            self.init(
                loadedSnapshots: EvaluationWorld.resolveSnapshots(snapshots),
                compiledIDs: enabledPacks
            )
        } else {
            self.init(
                snapshots: snapshots,
                compiledPacks: PackCoverage.unioningDayOne(WalkedPackIDs(ids: [])).compiled
            )
        }
    }

    /// Compile-set constructor. Walk lists must go through `PackCoverage` first.
    package init(snapshots: [PackSnapshot]?, compiledPacks: CompiledPackIDs) {
        self.init(
            loadedSnapshots: EvaluationWorld.resolveSnapshots(snapshots),
            compiledIDs: compiledPacks.ids
        )
    }

    private init(loadedSnapshots: [PackSnapshot], compiledIDs: [PackID]) {
        let engine = ICUPatternEngine()
        let warmed = CoreWarmup.prepare(
            snapshots: loadedSnapshots,
            enabledPacks: compiledIDs,
            engine: engine
        )
        self.snapshots = loadedSnapshots
        self.engine = engine
        self.compiled = warmed.compiled
        self.corePacksReady = warmed.ready
    }

    /// Sorted IDs that were compiled for this session. Empty `enabledPacks` compiles none.
    package var compiledPackIDs: [PackID] {
        compiled.packs.map(\.snapshot.id).sorted { $0.rawValue < $1.rawValue }
    }

    public static var missingCore: EvaluateSession {
        EvaluateSession(snapshots: [], enabledPacks: dayOnePackIDs)
    }

    public static var uncompilableCore: EvaluateSession {
        EvaluateSession(
            snapshots: BrokenCoreSnapshots.uncompilableResetHard(),
            enabledPacks: dayOnePackIDs
        )
    }

    /// Pack-only evaluate. Product decisions use `evaluateWithSemantics`.
    package func evaluate(
        _ request: EvaluationRequest,
        secretPaths: SecretPathDecider = .dayOne
    ) -> EvaluationResult {
        if !corePacksReady {
            return EvaluationResult(
                outcome: .indeterminate(.corePacksUnavailable),
                matchingView: Normalize.matchingView(of: request.command)
            )
        }
        return engineEvaluate(
            request,
            packs: snapshots,
            secretPaths: secretPaths,
            engine: engine,
            compiled: compiled
        )
    }

    /// `evaluate` with `rules` as the only rules of their packs, and those as
    /// the only packs: what they say of a command that another rule stops first.
    func evaluate(
        _ request: EvaluationRequest, onlyRules rules: Set<RuleID>, secretPaths: SecretPathDecider,
        patternBudget: PatternBudget
    ) -> EvaluationResult {
        let ids = Set(rules.map(\.pack))
        var request = request
        request.enabledPacks = request.enabledPacks.filter(ids.contains)
        let only = compiled.packs.map { pack in
            var pack = pack
            if ids.contains(pack.snapshot.id) {
                pack.destructive.removeAll { rules.contains(RuleID(pack: pack.snapshot.id, pattern: $0.rule.name)) == false }
            }
            return pack
        }
        return engineEvaluate(
            request, packs: snapshots, secretPaths: secretPaths, engine: engine,
            compiled: CompiledPacks(packs: only, quarantined: compiled.quarantined), patternBudget: patternBudget)
    }

    /// The evaluation door on this session's compiled packs: pack evaluate,
    /// then unwrap, analyze, and apply semantic policy. Path / cwd / repo I/O
    /// stays with the caller via `filesystemProbe`. Git facts stay with the
    /// caller via `gitProbe`. Defaults are unprobed.
    ///
    /// Missing core packs stay `indeterminate` for every command, including empty
    /// input that bare `evaluate` would allow. The Engine door still runs so
    /// unwrap / probe / analyze attach; the session then floors the outcome.
    public func evaluateWithSemantics(
        _ request: EvaluationRequest,
        secretPaths: SecretPathDecider = .dayOne,
        workingDirectory: WorkingDirectory? = nil,
        gitProbe: (UnwrapOutcome) -> GitAnalysisWorld = { _ in .unprobed },
        filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld = { _ in .unprobed },
        policy: EffectiveActionPolicy = .empty,
        patternBudget: PatternBudget = PatternBudget()
    ) -> EvaluationResult {
        var memo = EvaluationMemo()
        return evaluateWithSemantics(
            request, secretPaths: secretPaths, workingDirectory: workingDirectory, gitProbe: gitProbe,
            filesystemProbe: filesystemProbe, policy: policy, patternBudget: patternBudget, memo: &memo)
    }

    /// `evaluateWithSemantics` sharing one call's `memo` across passes
    /// (`EvaluationMemo`): the shell door's typed and alias-resolution
    /// passes derive each parse and scan once.
    public func evaluateWithSemantics(
        _ request: EvaluationRequest,
        secretPaths: SecretPathDecider = .dayOne,
        workingDirectory: WorkingDirectory? = nil,
        gitProbe: (UnwrapOutcome) -> GitAnalysisWorld = { _ in .unprobed },
        filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld = { _ in .unprobed },
        policy: EffectiveActionPolicy = .empty,
        patternBudget: PatternBudget = PatternBudget(),
        judgesHiddenCommands: Bool = true,
        memo: inout EvaluationMemo
    ) -> EvaluationResult {
        let result = engineEvaluateWithSemantics(
            request,
            packs: snapshots,
            secretPaths: secretPaths,
            engine: engine,
            compiled: compiled,
            workingDirectory: workingDirectory,
            gitProbe: gitProbe,
            filesystemProbe: filesystemProbe,
            policy: policy,
            patternBudget: patternBudget,
            judgesHiddenCommands: judgesHiddenCommands,
            memo: &memo
        )
        guard corePacksReady else {
            return EvaluationResult(
                outcome: .indeterminate(.corePacksUnavailable),
                matchingView: Normalize.matchingView(of: request.command),
                analysis: result.analysis
            )
        }
        return result
    }
}

// The `RVEngine` anchor enum shadows the module name and the members shadow
// the globals inside the struct, so the Engine doors are reached through
// file-private shims. Not indirection for its own sake — name collision.
private func engineEvaluate(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: ICUPatternEngine,
    compiled: CompiledPacks<ICUCompiledPattern>,
    patternBudget: PatternBudget = PatternBudget()
) -> EvaluationResult {
    evaluate(
        request,
        packs: packs,
        secretPaths: secretPaths,
        engine: engine,
        compiled: compiled,
        patternBudget: patternBudget
    )
}

private func engineEvaluateWithSemantics(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: ICUPatternEngine,
    compiled: CompiledPacks<ICUCompiledPattern>,
    workingDirectory: WorkingDirectory?,
    gitProbe: (UnwrapOutcome) -> GitAnalysisWorld,
    filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld,
    policy: EffectiveActionPolicy,
    patternBudget: PatternBudget,
    judgesHiddenCommands: Bool,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    evaluateWithSemantics(
        request,
        packs: packs,
        secretPaths: secretPaths,
        engine: engine,
        compiled: compiled,
        workingDirectory: workingDirectory,
        gitProbe: gitProbe,
        filesystemProbe: filesystemProbe,
        policy: policy,
        patternBudget: patternBudget,
        judgesHiddenCommands: judgesHiddenCommands,
        memo: &memo
    )
}
