import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPolicy
import RVUndo

/// Where rvd's decision path keeps an undo copy (H3). What an agent's
/// command deletes or writes over is copied before the reply
/// (`CommandCopies`, `GatedEffect.keepCopy`), whether or not a copy can be
/// made. Two kinds of stop run only because their copy is whole, so theirs
/// is kept before the decision: a lean cut that needs one (`keepFirst`) and
/// an ask on an agent with no prompt (`request`, `keepWholly`).
enum UndoHookPoint {
    /// The longest a copy may take on the hook path. Only tests set it, so
    /// that a busy machine does not decide what they check.
    @TaskLocal static var budget = UndoLimits.defaultBudget
    /// Hook budget left over for everything after the copy (effects,
    /// reply). Less than this left: no copy, the reply matters more.
    static let replyMargin: Duration = .milliseconds(2_500)
    /// Below this, a copy would only half finish: skip it.
    static let smallestUseful: Duration = .milliseconds(200)

    /// What a copy may take before a reply due at `deadline`. Nil: too
    /// little to start one.
    static func budget(before deadline: ContinuousClock.Instant?, now: ContinuousClock.Instant) -> Duration? {
        let left = deadline.map { min(budget, $0 - now - replyMargin) } ?? budget
        return left >= smallestUseful ? left : nil
    }

    /// The copy an ask-tier stop needs before it may run, or nil: `UndoPlan`
    /// knows none for it, no agent asked, or no time is left.
    static func request(
        for result: EvaluationResult, command: ShellCommand, cwd: WorkingDirectory?, host: LedgerHost,
        deadline: HookDeadline? = HookDeadline.current,
        now: ContinuousClock.Instant = .now
    ) -> UndoRequest? {
        guard case .hook(let hookHost) = host, let cwd,
              let target = UndoPlan.target(for: result.analysis, cwd: cwd.rawValue),
              let budget = budget(before: deadline?.expiresAt, now: now)
        else { return nil }
        return UndoRequest(
            target: target, cwd: cwd.rawValue, command: LiveEventRedaction.command(command.rawValue, home: nil),
            host: hookHost.rawValue, reason: .asked, budget: budget, deadline: now + budget,
            call: DecisionCall.current?.id)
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
        guard case .hook(let hookHost) = host, let budget = budget(before: deadline, now: now) else { return false }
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
                reason: .watched, budget: until - .now, deadline: until, unread: copy.unread,
                call: DecisionCall.current?.id)
            if UndoKeeper.keptWholly(UndoKeeper.keep(request, in: store)) == false { keptAll = false }
        }
        return keptAll
    }

    /// Keeps the copy in the owner's store. Never fails the decision.
    static func keep(_ request: UndoRequest, home: HomeDirectory) {
        UndoKeeper.keep(request, in: UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home)))
    }

    /// The hook-local evaluator's copies, in what is left before
    /// `deadline`. A copy cut short is no copy, and the command runs.
    static func keepInTime(_ effects: [GatedEffect], home: HomeDirectory, deadline: ContinuousClock.Instant) {
        for case .keepCopy(var request) in effects {
            request.deadline = request.deadline.map { min($0, deadline) } ?? deadline
            keep(request, home: home)
        }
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

    /// Keeps the copies now, before the decision, and says whether the
    /// whole way back was kept. A lean cut that needs one, the rebase
    /// exception and the ask-tier run on an agent with no prompt depend on
    /// it: no way back, no run, and then no copy stays.
    static func keepWholly(_ requests: [UndoRequest], home: HomeDirectory) -> Bool {
        UndoKeeper.keepWholly(requests, in: UndoStore.inConfigDirectory(RVPolicyPaths.configDirectory(home: home)))
    }
}
