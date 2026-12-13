import RVDomain

/// The evaluation door: pack evaluate, then unwrap, analyze, and apply
/// semantic policy in one composition.
///
/// Pack deny / indeterminate is a floor — semantic stages can only tighten an
/// allow. Path / cwd / repo I/O stays outside the Engine: callers inject
/// filesystem facts through `filesystemProbe`, and git facts through
/// `gitProbe`, each called once with the unwrapped outcome. Defaults are
/// unprobed. The Policy gate is downstream of this door, never inside it.
public func evaluateWithSemantics<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider = .dayOne,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    workingDirectory: WorkingDirectory? = nil,
    gitProbe: (UnwrapOutcome) -> GitAnalysisWorld = { _ in .unprobed },
    filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld = { _ in .unprobed },
    policy: EffectiveActionPolicy = .empty,
    patternBudget: PatternBudget = PatternBudget()
) -> EvaluationResult {
    var memo = EvaluationMemo()
    return evaluateWithSemantics(
        request, packs: packs, secretPaths: secretPaths, engine: engine, compiled: compiled,
        workingDirectory: workingDirectory, gitProbe: gitProbe, filesystemProbe: filesystemProbe,
        policy: policy, patternBudget: patternBudget, memo: &memo
    )
}

/// The evaluation door with a caller-held `memo`: a caller that runs the
/// door more than once for one call (the shell door's typed and
/// alias-resolution passes) shares one memo so the parses and scans both
/// passes need run once. Same packs and compiled packs on every pass.
public func evaluateWithSemantics<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider = .dayOne,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    workingDirectory: WorkingDirectory? = nil,
    gitProbe: (UnwrapOutcome) -> GitAnalysisWorld = { _ in .unprobed },
    filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld = { _ in .unprobed },
    policy: EffectiveActionPolicy = .empty,
    patternBudget: PatternBudget = PatternBudget(),
    memo: inout EvaluationMemo
) -> EvaluationResult {
    var budget = patternBudget
    let request = request.strippingInertComments(memo: &memo)
    func judge(_ request: EvaluationRequest) -> EvaluationResult {
        evaluateSemanticsOnce(
            request,
            packs: packs,
            secretPaths: secretPaths,
            engine: engine,
            compiled: compiled,
            workingDirectory: workingDirectory,
            gitProbe: gitProbe,
            filesystemProbe: filesystemProbe,
            policy: policy,
            patternBudget: &budget,
            memo: &memo
        )
    }
    // An alias body is judged by the same door: `git -c alias.p=push p`
    // is a remote push only the semantic stage can see.
    func door(_ request: EvaluationRequest) -> EvaluationResult {
        gateAliases(
            judge(request), command: request.command, packs: packs, enabledPacks: request.enabledPacks,
            expand: { memo.aliasExpansion($0) }
        ) { expansion in
            var inner = request
            inner.command = expansion
            return judge(inner)
        }
    }
    // `pu\sh` is judged as `push` too, and what runs inside `$( )` and
    // backticks is judged as a command of its own; each only tightens.
    func full(_ request: EvaluationRequest) -> EvaluationResult {
        let spelled = resolvingSpellings(door(request), command: request.command) { resolved in
            var inner = request
            inner.command = resolved
            return door(inner)
        }
        return judgingSubstitutions(spelled, command: request.command) { body in
            var inner = request
            inner.command = body
            return full(inner)
        }
    }
    return full(request)
}

private func evaluateSemanticsOnce<E: PatternEngine>(
    _ request: EvaluationRequest,
    packs: [PackSnapshot],
    secretPaths: SecretPathDecider,
    engine: E,
    compiled: CompiledPacks<E.Compiled>,
    workingDirectory: WorkingDirectory?,
    gitProbe: (UnwrapOutcome) -> GitAnalysisWorld,
    filesystemProbe: (UnwrapOutcome) -> FilesystemAnalysisWorld,
    policy: EffectiveActionPolicy,
    patternBudget: inout PatternBudget,
    memo: inout EvaluationMemo
) -> EvaluationResult {
    // The unresolved-invocation ask waits for the door's own gate, so a
    // semantic deny below still wins over it.
    let pack = evaluateGated(
        request,
        packs: packs,
        secretPaths: secretPaths,
        engine: engine,
        compiled: compiled,
        patternBudget: &patternBudget,
        floorUnresolved: false,
        memo: &memo
    )
    let unwrapped = memo.unwrap(request.command, workingDirectory: workingDirectory)
    // The probes read the filesystem and git: they run on every pass.
    let gitWorld = gitProbe(unwrapped)
    let filesystemWorld = filesystemProbe(unwrapped)
    let analysis = memo.analysis(unwrapped: unwrapped, gitWorld: gitWorld, filesystemWorld: filesystemWorld)
    return memo.applying(ApplyEntry.Key(
        pack: pack,
        analysis: analysis,
        command: request.command,
        gitWorld: gitWorld,
        filesystemWorld: filesystemWorld,
        enabledPacks: request.enabledPacks,
        policy: policy
    ))
}
