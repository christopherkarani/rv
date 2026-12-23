import RVDomain
import RVPolicy
import Testing
@testable import RVService
import RVHistory

/// AC-004: every `(guardMode, wouldBe?, observeOnlyStop)` that
/// `decideVerdict` returned before `Disposition` maps to a disposition
/// whose `GatedVerdict` reads back the old values, the derived properties
/// included. Each row is one return site of `decideVerdict`, with the old
/// flags and the disposition spelled out.
@Suite("Disposition")
struct DispositionTests {
    /// The flags `GatedVerdict` stored before `Disposition`, read through
    /// its old computed properties, verbatim.
    struct OldFlags: Sendable {
        let guardMode: GuardMode
        let wouldBe: GatedVerdict.WouldBe?
        let observeOnlyStop: Bool

        func stoppedInObserve(_ result: EvaluationResult) -> Bool {
            guardMode == .observe && wouldBe == nil && result.decision != .allow
        }

        func stoppedInEveryMode(_ result: EvaluationResult) -> Bool {
            stoppedInObserve(result) && observeOnlyStop == false
        }

        func shown(_ result: EvaluationResult) -> EvaluationResult { wouldBe?.result ?? result }

        func observeOverrode(_ result: EvaluationResult) -> Bool {
            guard let wouldBe else { return false }
            return wouldBe.result.decision != result.decision
        }
    }

    /// The `decideVerdict` return a row stands for.
    enum Site: Sendable {
        /// The observe branch (watch mode, or a confirmed lean cut), with
        /// or without the Policy-gate preview.
        case observeBranch(previewed: Bool)
        /// An ask-tier stop that ran with its way back kept.
        case askRan
        /// The final return, after the Policy gate.
        case enforceBranch(FloorEffect)
    }

    enum Expected: Sendable, Equatable {
        case enforced
        case observed(previewed: Bool)
        case leanWatched(previewed: Bool)
        case observeFloored(FloorEffect)
    }

    struct Row: Sendable, CustomTestStringConvertible {
        let site: Site
        let configured: GuardMode
        /// The finished decisions the row covers: nil for any.
        let finishedAllows: Bool?
        let oldGuardMode: GuardMode
        let oldPreviewed: Bool
        let oldObserveOnlyStop: Bool
        let expected: Expected

        var testDescription: String { "\(site) \(configured) allows:\(String(describing: finishedAllows)) → \(expected)" }
    }

    static let table: [Row] = [
        // G:672 / G:688, configured observe: watch mode.
        Row(site: .observeBranch(previewed: false), configured: .observe, finishedAllows: nil,
            oldGuardMode: .observe, oldPreviewed: false, oldObserveOnlyStop: false, expected: .observed(previewed: false)),
        Row(site: .observeBranch(previewed: true), configured: .observe, finishedAllows: nil,
            oldGuardMode: .observe, oldPreviewed: true, oldObserveOnlyStop: false, expected: .observed(previewed: true)),
        // G:672 / G:688, configured enforce: only `leanWatched` hands the observe branch an enforce mode.
        Row(site: .observeBranch(previewed: false), configured: .enforce, finishedAllows: nil,
            oldGuardMode: .enforce, oldPreviewed: false, oldObserveOnlyStop: false, expected: .leanWatched(previewed: false)),
        Row(site: .observeBranch(previewed: true), configured: .enforce, finishedAllows: nil,
            oldGuardMode: .enforce, oldPreviewed: true, oldObserveOnlyStop: false, expected: .leanWatched(previewed: true)),
        // G:711: the ask-ran return.
        Row(site: .askRan, configured: .observe, finishedAllows: nil,
            oldGuardMode: .observe, oldPreviewed: false, oldObserveOnlyStop: false, expected: .observeFloored(.none)),
        Row(site: .askRan, configured: .enforce, finishedAllows: nil,
            oldGuardMode: .enforce, oldPreviewed: false, oldObserveOnlyStop: false, expected: .enforced),
        // G:737: the final return. A floor raise happens only under configured observe.
        Row(site: .enforceBranch(.none), configured: .observe, finishedAllows: nil,
            oldGuardMode: .observe, oldPreviewed: false, oldObserveOnlyStop: false, expected: .observeFloored(.none)),
        Row(site: .enforceBranch(.raised), configured: .observe, finishedAllows: false,
            oldGuardMode: .observe, oldPreviewed: false, oldObserveOnlyStop: true, expected: .observeFloored(.raised)),
        Row(site: .enforceBranch(.raised), configured: .observe, finishedAllows: true,
            oldGuardMode: .observe, oldPreviewed: false, oldObserveOnlyStop: false, expected: .observeFloored(.none)),
        Row(site: .enforceBranch(.none), configured: .enforce, finishedAllows: nil,
            oldGuardMode: .enforce, oldPreviewed: false, oldObserveOnlyStop: false, expected: .enforced),
    ]

    static let rule = RuleID(pack: PackID(unchecked: "core.git"), pattern: "force-push")
    static let deny = EvaluationResult(outcome: .deny(Deny(ruleID: rule, reason: "no"), matched: nil))
    static let results: [EvaluationResult] = [
        EvaluationResult(outcome: .plain), deny, EvaluationResult(outcome: .indeterminate(.budgetExhausted)),
    ]
    static let wouldBes: [GatedVerdict.WouldBe] = [
        GatedVerdict.WouldBe(result: EvaluationResult(outcome: .plain), authorization: .allow),
        GatedVerdict.WouldBe(result: deny, authorization: .denyPinned),
        GatedVerdict.WouldBe(result: deny, authorization: .ask),
        GatedVerdict.WouldBe(
            result: EvaluationResult(outcome: .indeterminate(.inlineProgramNeedsJudge)), authorization: .denyPinned),
    ]

    @Test("old flags map to a disposition that reads them back", arguments: table)
    func readsBack(row: Row) {
        for result in Self.results {
            if let allows = row.finishedAllows, allows != (result.decision == .allow) { continue }
            let previews: [GatedVerdict.WouldBe?] = row.oldPreviewed ? Self.wouldBes : [nil]
            for wouldBe in previews {
                let disposition: Disposition = switch row.site {
                case .observeBranch: .observeBranch(configured: row.configured, wouldBe: wouldBe)
                case .askRan: .enforceBranch(configured: row.configured, floor: .none, finished: result)
                case .enforceBranch(let floor): .enforceBranch(configured: row.configured, floor: floor, finished: result)
                }
                let expected: Disposition = switch row.expected {
                case .enforced: .enforced
                case .observed: .observed(wouldBe: wouldBe)
                case .leanWatched: .leanWatched(wouldBe: wouldBe)
                case .observeFloored(let floor): .observeFloored(floor)
                }
                #expect(disposition == expected, "\(result.decision) \(String(describing: wouldBe))")
                let old = OldFlags(guardMode: row.oldGuardMode, wouldBe: wouldBe, observeOnlyStop: row.oldObserveOnlyStop)
                let verdict = GatedVerdict(result: result, disposition: disposition)
                let context = "\(result.decision) \(String(describing: wouldBe))"
                #expect(verdict.result == result, "\(context)")
                #expect(verdict.guardMode == old.guardMode, "\(context)")
                #expect(verdict.wouldBe == old.wouldBe, "\(context)")
                #expect(verdict.observeOnlyStop == old.observeOnlyStop, "\(context)")
                #expect(verdict.stoppedInObserve == old.stoppedInObserve(result), "\(context)")
                #expect(verdict.stoppedInEveryMode == old.stoppedInEveryMode(result), "\(context)")
                #expect(verdict.shown == old.shown(result), "\(context)")
                #expect(verdict.observeOverrode == old.observeOverrode(result), "\(context)")
            }
        }
    }

    @Test("init(result:) is enforced and reads as the old defaults")
    func plainInitIsEnforced() {
        for result in Self.results {
            let verdict = GatedVerdict(result: result)
            #expect(verdict.disposition == .enforced)
            #expect(verdict.guardMode == .enforce && verdict.wouldBe == nil && verdict.observeOnlyStop == false)
            #expect(verdict.stoppedInObserve == false && verdict.stoppedInEveryMode == false)
            #expect(verdict.shown == result && verdict.observeOverrode == false)
        }
    }

    @Test("a raised floor stops in observe only")
    func raisedFloor() {
        let verdict = GatedVerdict(result: Self.deny, disposition: .observeFloored(.raised))
        #expect(verdict.guardMode == .observe && verdict.wouldBe == nil && verdict.observeOnlyStop)
        #expect(verdict.stoppedInObserve && !verdict.stoppedInEveryMode)
    }

    // MARK: The wiring: what `decideVerdict` itself returns

    /// A real command through `decideVerdict` under hand-built inputs: the
    /// table above proves the helpers, this proves each return site hands
    /// them the right configured mode, floor and preview.
    struct Wiring: Sendable, CustomTestStringConvertible {
        let command: String
        let configured: GuardMode
        let stops: StopList
        let intent: EvaluationIntent
        let previewsWouldBe: Bool
        let expected: Expected
        /// What the door returns: an allow for an observe branch, else a stop.
        let allows: Bool

        var testDescription: String {
            "\(command) \(configured) \(stops) \(intent) previews:\(previewsWouldBe) → \(expected)"
        }
    }

    static let wiring: [Wiring] = [
        // Watch mode: the observe branch decided, with a would-be when one was previewed
        // (a peek only when asked, an apply because its denial row records it).
        Wiring(command: "touch /etc/rv-watched", configured: .observe, stops: .full, intent: .peek,
               previewsWouldBe: true, expected: .observed(previewed: true), allows: true),
        Wiring(command: "touch /etc/rv-watched", configured: .observe, stops: .full, intent: .peek,
               previewsWouldBe: false, expected: .observed(previewed: false), allows: true),
        Wiring(command: "touch /etc/rv-watched", configured: .observe, stops: .full, intent: .apply,
               previewsWouldBe: false, expected: .observed(previewed: true), allows: true),
        // The observe floor took it: raised for what enforce lets run, plain for what it stops too.
        // Build 29: stopping rvd is on the stop list (`core.secrets:rvd-stop`), so enforce
        // stops `pkill rvd` too; a program's text naming it is what only observe floors.
        Wiring(command: "pkill rvd", configured: .observe, stops: .full, intent: .apply,
               previewsWouldBe: false, expected: .observeFloored(.none), allows: false),
        Wiring(command: "python3 -c \"print('pkill rvd')\"", configured: .observe, stops: .full, intent: .apply,
               previewsWouldBe: false, expected: .observeFloored(.raised), allows: false),
        Wiring(command: "rm -rf /", configured: .observe, stops: .full, intent: .apply,
               previewsWouldBe: false, expected: .observeFloored(.none), allows: false),
        // Enforce: the enforce branch decided, whatever the stop list.
        Wiring(command: "touch /etc/rv-watched", configured: .enforce, stops: .full, intent: .apply,
               previewsWouldBe: false, expected: .enforced, allows: false),
        Wiring(command: "git push", configured: .enforce, stops: .full, intent: .peek,
               previewsWouldBe: true, expected: .enforced, allows: false),
        Wiring(command: "git push --force origin feature", configured: .enforce, stops: .lean, intent: .apply,
               previewsWouldBe: false, expected: .enforced, allows: false),
        // A lean cut under configured enforce runs as the observe branch: leanWatched, not observed.
        Wiring(command: "git push", configured: .enforce, stops: .lean, intent: .peek,
               previewsWouldBe: true, expected: .leanWatched(previewed: true), allows: true),
        Wiring(command: "git push", configured: .enforce, stops: .lean, intent: .peek,
               previewsWouldBe: false, expected: .leanWatched(previewed: false), allows: true),
        Wiring(command: "git push", configured: .enforce, stops: .lean, intent: .apply,
               previewsWouldBe: false, expected: .leanWatched(previewed: true), allows: true),
        // The same command under configured observe is watch mode, whatever the stop list.
        Wiring(command: "git push", configured: .observe, stops: .lean, intent: .peek,
               previewsWouldBe: true, expected: .observed(previewed: true), allows: true),
    ]

    @Test("decideVerdict returns the disposition of the branch that decided", arguments: wiring)
    func decideVerdictNamesTheBranch(row: Wiring) async throws {
        let place = try LeanStopsTests.place()
        defer { LeanStopsTests.remove(place) }
        let home = place.lean
        let inputs = EvaluationInputs(
            guardMode: row.configured,
            judge: JudgeSelection(engine: .ft, bundle: nil, shadow: false, enabled: false),
            store: .gather(home: home, cwd: place.cwd), stops: row.stops)
        let decided = await GatedEvaluate().decideVerdict(
            row.intent, GatedEvaluate.makeRequest(command: ShellCommand(rawValue: row.command), home: home),
            cwd: place.cwd, home: home, grants: EphemeralAllowOnceTable(), now: LeanStopsTests.now,
            allowlist: { AllowlistSnapshot(entries: []) }, host: .tty, tool: .bash,
            previewsWouldBe: row.previewsWouldBe, inputs: inputs)
        let actual: Expected = switch decided.disposition {
        case .enforced: .enforced
        case .observed(let wouldBe): .observed(previewed: wouldBe != nil)
        case .leanWatched(let wouldBe): .leanWatched(previewed: wouldBe != nil)
        case .observeFloored(let floor): .observeFloored(floor)
        }
        #expect(actual == row.expected, "\(row.testDescription): got \(decided.disposition)")
        #expect((decided.result.decision == .allow) == row.allows, "\(row.testDescription): \(decided.result.decision)")
    }
}
