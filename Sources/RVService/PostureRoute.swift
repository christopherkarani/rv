import RVDomain

/// Which kind of door asks `GatedEvaluate.posture`: a file tool, or a shell
/// command (which also runs the script screen and the judge).
enum DoorKind: Sendable, CaseIterable {
    case file, shell
}

/// The tier `GatedEvaluate.posture` takes once the observe floor and the
/// ask-tier stop segment have run. Picked from values only; the script
/// screen, the judge and lean confirmation stay effectful steps in
/// `posture`.
enum PostureRoute: Sendable, Equatable {
    /// File door, observe: the door allows and records the would-be.
    case fileObserve
    /// File door, enforce (configured, or raised by the observe floor).
    case fileEnforce
    /// Shell door, observe, judge opted out: the would-be is the packs-only
    /// answer enforce gives.
    case shellObservePacksOnly
    /// Shell door, observe, shadow judge: packs-only would-be, the judge
    /// only logs.
    case shellObserveShadow
    /// Shell door, observe, live judge: the judge shapes the would-be.
    case shellObserveJudge
    /// Shell door, enforce with the lean stop list: lean applies only when
    /// `leanWatched` confirms it; otherwise this is `shellEnforce`.
    case shellLeanCandidate
    /// Shell door, enforce: script screen, then the judge.
    case shellEnforce

    /// The tier for one evaluation. `configured` is the guard mode the
    /// inputs read; `effective` is that mode, or enforce when the observe
    /// floor raised it. Judge flags count only on an observe shell door.
    /// Lean needs enforce both configured and effective, so an observe
    /// floor raise never lets a cut deny run. Configured enforce with an
    /// effective observe never happens and reads as enforce (fail closed).
    static func of(
        configured: GuardMode, effective: GuardMode, door: DoorKind,
        judgeEnabled: Bool, judgeShadow: Bool, stops: StopList
    ) -> PostureRoute {
        let observing = configured == .observe && effective == .observe
        switch door {
        case .file:
            return observing ? .fileObserve : .fileEnforce
        case .shell where observing:
            guard judgeEnabled else { return .shellObservePacksOnly }
            return judgeShadow ? .shellObserveShadow : .shellObserveJudge
        case .shell:
            let lean = configured == .enforce && effective == .enforce && stops == .lean
            return lean ? .shellLeanCandidate : .shellEnforce
        }
    }
}
