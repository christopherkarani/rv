import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPolicy
import RVUndo

/// Where rvd's decision path asks for an undo copy (H3). `GatedEvaluate`
/// calls `request` at the two moments a destructive command goes through
/// that rv would otherwise stop: an observe-mode would-be deny, and a deny
/// an allow-once grant (a terminal unlock or a review approval) let
/// through. Every other decision pays nothing: no I/O happens here, and
/// `UndoPlan` returns nil for anything that is not a reset, discard,
/// clean or delete (and, where watch mode or the lean list lets it run, a
/// write that replaces a file outside the repository). The copy itself runs with the gated effects
/// (`GatedEffect.keepCopy`), before the reply, inside `budget`.
enum UndoHookPoint {
    /// The longest a copy may take on the hook path. Only tests set it, so
    /// that a busy machine does not decide what they check.
    @TaskLocal static var budget = UndoLimits.defaultBudget
    /// Hook budget left over for everything after the copy (effects,
    /// reply). Less than this left: no copy, the reply matters more.
    static let replyMargin: Duration = .milliseconds(2_500)
    /// Below this, a copy would only half finish: skip it.
    static let smallestUseful: Duration = .milliseconds(200)

    /// The copy to keep before `result`'s command runs, or nil.
    static func request(
        for result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, host: LedgerHost,
        reason: UndoReason, outside: Bool = false, keptFirst: Bool = false,
        deadline: HookDeadline? = HookDeadline.current,
        now: ContinuousClock.Instant = .now
    ) -> UndoRequest? {
        guard case .hook(let hookHost) = host, let cwd else { return nil }
        // `outside`: a write outside the repository rv lets run also keeps
        // the files it replaces. Only where the command runs anyway: never
        // on the ask-tier path, where a kept way back is what lets it run.
        // A copy-first lean cut kept its copy before it was let through.
        if keptFirst, case .deny(let deny) = result.decision, LeanStops.copyFirstRules.contains(deny.ruleID) {
            return nil
        }
        let planned = UndoPlan.target(for: result.analysis, cwd: cwd.rawValue)
            ?? (outside ? UndoPlan.outsideTarget(for: result.analysis, cwd: cwd.rawValue) : nil)
        guard let target = planned else { return nil }
        var budget = Self.budget
        if let deadline {
            budget = min(budget, deadline.expiresAt - now - replyMargin)
        }
        guard budget >= smallestUseful else { return nil }
        return UndoRequest(
            target: target, cwd: cwd.rawValue, command: LiveEventRedaction.command(command.rawValue, home: nil),
            host: hookHost.rawValue, reason: reason, budget: budget, deadline: now + budget)
    }

    /// Keeps, now, every copy a copy-first lean cut needs
    /// (`LeanStops.demotion`), and says whether each was kept whole: only
    /// then does the command run. Over a limit, past the deadline, on a
    /// door that is not an agent's hook or with no home, it stops. A folder
    /// with no repository at or above it has nothing git could overwrite.
    /// A peek keeps nothing: it says what an agent's run would do once the
    /// copy is kept.
    static func keepFirst(
        _ copies: [CopyFirst], command: ShellCommand, host: LedgerHost, home: HomeDirectory?, isPeek: Bool,
        deadline: ContinuousClock.Instant? = JudgeOffload.hookDeadline ?? HookDeadline.current?.expiresAt,
        now: ContinuousClock.Instant = .now
    ) -> Bool {
        guard copies.isEmpty == false else { return true }
        // With no home there is no store to keep a copy in.
        guard let home else { return false }
        if isPeek { return true }
        guard case .hook(let hookHost) = host else { return false }
        var budget = Self.budget
        if let deadline { budget = min(budget, deadline - now - replyMargin) }
        guard budget >= smallestUseful else { return false }
        let until = now + budget
        let store = UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home))
        // Every copy is tried, each in the time left: one that fails does
        // not keep the others from being kept (best effort on lean).
        var keptAll = true
        for copy in copies {
            // Files a write replaces are kept wherever they are; a git
            // copy needs a repository.
            if case .outsidePaths = copy.target {} else if UndoRepository.isOutsideEveryRepository(copy.cwd) {
                continue
            }
            guard until - .now >= smallestUseful else { return false }
            let request = UndoRequest(
                target: copy.target, cwd: copy.cwd,
                command: LiveEventRedaction.command(command.rawValue, home: nil), host: hookHost.rawValue,
                reason: .watched, budget: until - .now, deadline: until, unread: copy.unread)
            if UndoKeeper.keptWholly(UndoKeeper.keep(request, in: store)) == false { keptAll = false }
        }
        return keptAll
    }

    /// Keeps the copy in the owner's store. Never fails the decision.
    static func keep(_ request: UndoRequest, home: HomeDirectory) {
        UndoKeeper.keep(request, in: UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home)))
    }

    /// Whether `request`'s way back is kept in the repository the command
    /// changes. A branch tip is read in the hook folder's repository, so
    /// only one plain `git branch …` there qualifies: no git option before
    /// the subcommand (`-C ../other`, `--git-dir=`, `-c`), no `GIT_*`
    /// variable, no chain, `cd`, substitution or redirect. Anything else
    /// has no way back and stops.
    static func keepsTheRightRepository(_ request: UndoRequest, command: ShellCommand) -> Bool {
        guard case .gitBranch = request.target else { return true }
        let raw = command.rawValue
        guard raw.contains(where: { ";&|\n\r`$()<>{}".contains($0) }) == false else { return false }
        let words = ShellPipeline.tokenize(raw).map(\.lexeme)
        guard words.count >= 2 else { return false }
        return (words[0] == "git" || words[0].hasSuffix("/git")) && words[1] == "branch"
    }

    /// Keeps the copy now, before the decision, and says whether the whole
    /// way back was kept (`UndoKeeper.keptWholly`). The ask-tier run on an
    /// agent with no prompt depends on it: no way back, no run.
    static func keepWholly(_ request: UndoRequest, home: HomeDirectory) -> Bool {
        UndoKeeper.keptWholly(
            UndoKeeper.keep(request, in: UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home))))
    }
}
