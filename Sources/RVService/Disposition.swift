import RVDomain

/// What the would-be verdict of an observed posture rests on.
enum WouldBeBasis: Sendable {
    /// The judge scored it (or no judge step applies).
    case judged
    /// Enforce's answer without the judge: the packs-only floor applies.
    case packsOnly
}

/// What the observe floor did to the result the enforce branch decides.
package enum FloorEffect: Sendable {
    case none
    /// The floor stopped what enforce lets run: stopping rvd or writing
    /// rv's install (`ObserveFloor` rule 2) and other raised allows.
    /// Enforce needs no such floor, since without rvd its hooks fail
    /// closed (ask or deny, never allow).
    case raised
}

/// Which branch of `GatedEvaluate.decideVerdict` decided, under which
/// configured guard mode.
package enum Disposition: Sendable, Equatable {
    /// The configured mode was enforce, and the enforce branch decided.
    case enforced
    /// The configured mode was observe, and the observe branch decided.
    /// `wouldBe` is nil when no preview ran.
    case observed(wouldBe: GatedVerdict.WouldBe?)
    /// The configured mode was enforce, and a lean cut ran as a watched
    /// stop (`GatedEvaluate.leanPosture`), with the observe branch. `wouldBe` is nil when
    /// no preview ran.
    case leanWatched(wouldBe: GatedVerdict.WouldBe?)
    /// The configured mode was observe, but the enforce branch decided.
    case observeFloored(FloorEffect)

    /// The observe branch decided: watch mode under observe, else a
    /// confirmed lean cut.
    static func observeBranch(configured: GuardMode, wouldBe: GatedVerdict.WouldBe?) -> Disposition {
        configured == .observe ? .observed(wouldBe: wouldBe) : .leanWatched(wouldBe: wouldBe)
    }

    /// The enforce branch decided `finished`. A raised floor counts only
    /// when `finished` still does not allow.
    static func enforceBranch(configured: GuardMode, floor: FloorEffect, finished: EvaluationResult) -> Disposition {
        guard configured == .observe else { return .enforced }
        return .observeFloored(floor == .raised && finished.decision != .allow ? .raised : .none)
    }

    /// The guard mode the evaluation read (enforce when none was read).
    var guardMode: GuardMode {
        switch self {
        case .enforced, .leanWatched: .enforce
        case .observed, .observeFloored: .observe
        }
    }

    /// The would-be verdict, when the observe branch previewed one.
    var wouldBe: GatedVerdict.WouldBe? {
        switch self {
        case .observed(let wouldBe), .leanWatched(let wouldBe): wouldBe
        case .enforced, .observeFloored: nil
        }
    }

    /// The observe floor raised what the enforce branch did not allow.
    var observeOnlyStop: Bool { self == .observeFloored(.raised) }
}

/// One `decideVerdict` answer: the verdict, the writes it asks for in
/// order, and which branch decided.
struct Decided {
    let result: EvaluationResult
    let effects: [GatedEffect]
    let disposition: Disposition
}
