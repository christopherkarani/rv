import Foundation
import RVDomain
import RVHooks
import RVIsolation
import RVPolicy
import Synchronization

/// rvd's budget stop (`rv usage`): when today's spend is at or past the
/// owner's line, a command or edit rv would let run gets the plain budget
/// stop card instead. A stop rv already made stays as it was. Watch mode
/// (`rv host mode … observe`) doesn't relax it: the owner drew this line on
/// purpose. `rv observe on` does: it has no floor, so the hook lets the
/// command run past this stop as past any other, with a note.
///
/// Counting never stops on a guess: no budget, a budget file rv can't
/// trust, or nothing counted means no stop. Today's sum is read at most
/// every `refresh` seconds; a mirror that didn't change costs one `stat`.
package final class SpendGate: Sendable {
    private struct Cached: Sendable {
        var at: Double
        var today: SpendToday
    }

    private let mirror: SpendMirror
    private let budgetFile: SpendBudgetFile
    private let calendar: SpendCalendar
    private let now: @Sendable () -> Double
    private let refresh: Double
    private let cache = Mutex<Cached?>(nil)

    package init(
        mirror: SpendMirror, budgetFile: SpendBudgetFile, calendar: SpendCalendar = SpendCalendar(),
        refresh: Double = 2, now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 }
    ) {
        self.mirror = mirror
        self.budgetFile = budgetFile
        self.calendar = calendar
        self.refresh = refresh
        self.now = now
    }

    /// For rvd: the owner's mirrors and config dir.
    package static func live(home: HomeDirectory?) -> SpendGate? {
        guard let home else { return nil }
        return SpendGate(
            mirror: SpendMirror(home: home.path),
            budgetFile: SpendBudgetFile(configDirectory: RVPolicyPaths.configDirectory(home: home)))
    }

    /// Today's spend and verdict, read again past `refresh` seconds.
    package func today() -> SpendToday {
        let time = now()
        if let cached = cache.withLock({ $0 }), time - cached.at < refresh, cached.today.day == calendar.day(time) {
            return cached.today
        }
        let today = SpendToday.read(mirror: mirror, budgetFile: budgetFile, calendar: calendar, now: time)
        cache.withLock { $0 = Cached(at: time, today: today) }
        return today
    }

    /// The deny for a spent budget, or nil while there is room.
    package func stop() -> Deny? {
        let today = today()
        switch today.verdict {
        case .spent(let spent, let limit):
            return Deny(ruleID: BuiltinRule.budgetSpent.ruleID, reason: Self.reason(spent: spent, limit: limit, estimate: today.total.isEstimate))
        case .noBudget, .under, .warned:
            return nil
        }
    }

    /// `today's budget is spent · ≈ $20.03 of $20 today`: the stop card's
    /// headline, then its fact line (`StopFacts.budget`).
    static func reason(spent: SpendMoney, limit: SpendMoney, estimate: Bool) -> String {
        "today's budget is spent · \(estimate ? "≈ " : "")\(spent.display) of \(limit.displayShort) today"
    }

    /// `result`, or the budget stop when rv would let it run and the
    /// budget is spent. A stop or a can't-check stays as rv decided.
    package static func gate(_ result: EvaluationResult, stop: Deny?) -> EvaluationResult {
        guard let stop else { return result }
        switch result.outcome {
        case .quickRejected, .plain, .safeOnly, .hit:
            return VerdictFloor.hold(
                result,
                EvaluationResult(outcome: .deny(stop, matched: nil), matchingView: result.matchingView, analysis: result.analysis))
        case .deny, .indeterminate:
            return result
        }
    }
}

extension HookEvaluateWorld {
    /// `world` with the budget stop over its shell and file doors. Nil
    /// `gate` (no home) passes `world` through.
    package static func spendGated(_ world: HookEvaluateWorld, gate: SpendGate?) -> HookEvaluateWorld {
        guard let gate else { return world }
        return HookEvaluateWorld(
            evaluate: { command, cwd in SpendGate.gate(await world.evaluate(command, cwd), stop: gate.stop()) },
            evaluateFile: { action, cwd in SpendGate.gate(await world.evaluateFile(action, cwd), stop: gate.stop()) },
            mintOnDeny: world.mintOnDeny,
            recordHostAsk: world.recordHostAsk,
            mintOnDenyWithCommand: world.mintOnDenyWithCommand,
            voice: world.voice,
            saferAllowed: world.saferAllowed,
            houseRules: world.houseRules,
            countStop: world.countStop,
            askOwnerForKey: world.askOwnerForKey
        )
    }
}
