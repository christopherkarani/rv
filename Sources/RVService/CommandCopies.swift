import RVDomain
import RVEngine
import RVHistory
import RVUndo

/// The copies one agent command needs before it runs, whatever let it run:
/// the files its text deletes or writes over (`CommandLosses`), wherever
/// they are, and the unsaved work a git command throws away. A copy never
/// decides anything here, but for `keepWholly`.
struct CommandCopies: Sendable {
    let losses: CommandLosses
    let command: ShellCommand
    let cwd: WorkingDirectory
    let home: HomePath?
    let host: HookHost

    /// What is already copied, because only a whole copy let the command
    /// run (`UndoHookPoint.keepFirst`, the ask tier).
    enum Kept: Sendable, Equatable {
        case nothing
        /// The work its git command throws away.
        case gitWork
        /// All the project's unsaved work.
        case project
    }

    /// `written` is the command with its literals written in place, and
    /// `command` the one the agent sent. Nil when nothing runs or no agent
    /// asked: a peek, a terminal caller, a call with no folder.
    init?(_ written: ShellCommand, sentAs command: ShellCommand, cwd: WorkingDirectory?, home: HomePath?, host: LedgerHost, isPeek: Bool) {
        guard isPeek == false, case .hook(let hookHost) = host, let cwd else { return nil }
        let spread = resolvingWordLists(written.rawValue).map(ShellCommand.init(rawValue:))
        self.losses = CommandLosses.of(spread ?? written, workingDirectory: cwd, home: home)
        self.command = command
        self.cwd = cwd
        self.home = home
        self.host = hookHost
    }

    /// The copies for a command that runs though `result` stops it, or
    /// because `result` allows it. No I/O: `UndoKeeper` looks at the disk.
    /// None when it loses nothing, or no time is left.
    func requests(
        for result: EvaluationResult, reason: UndoReason, kept: Kept = .nothing,
        deadline: ContinuousClock.Instant? = JudgeOffload.hookDeadline ?? HookDeadline.current?.expiresAt,
        now: ContinuousClock.Instant = .now
    ) -> [UndoRequest] {
        guard let budget = UndoHookPoint.budget(before: deadline, now: now) else { return [] }
        let shown = LiveEventRedaction.command(command.rawValue, home: nil)
        var requests: [UndoRequest] = []
        func ask(_ target: UndoTarget, in folder: String) {
            let request = UndoRequest(
                target: target, cwd: folder, command: shown, host: host.rawValue, reason: reason, budget: budget,
                deadline: now + budget, call: DecisionCall.current?.id)
            if requests.contains(request) == false { requests.append(request) }
        }
        if kept == .nothing {
            for run in losses.gitRuns {
                if let target = UndoPlan.target(for: run.action) { ask(target, in: run.folder ?? cwd.rawValue) }
            }
        }
        // The project's copy holds nothing its text names outside it.
        var files = kept == .project ? losses.outside(cwd.rawValue) : losses
        files.gitRuns = []
        // A command rv can't read may write over any file of the project.
        if kept != .project, Self.isUnread(result) { files.unplaced = true }
        if files.changesNoFile == false { ask(.losses(files), in: cwd.rawValue) }
        return requests
    }

    func effects(for result: EvaluationResult, reason: UndoReason, kept: Kept = .nothing) -> [GatedEffect] {
        requests(for: result, reason: reason, kept: kept).map { .keepCopy($0) }
    }

    /// The copies for a would-be stop, or a plain allow, that watch mode or
    /// the lean list (`isLean`) runs.
    func effects(running wouldBe: EvaluationResult, isLean: Bool) -> [GatedEffect] {
        guard isLean else { return effects(for: wouldBe, reason: wouldBe.decision == .allow ? .allowed : .watched) }
        return effects(for: wouldBe, reason: .watched, kept: keptFirst(wouldBe))
    }

    /// Keeps every copy now, and says whether each holds all it should.
    /// With none to make there is no way back: false.
    func keepWholly(for result: EvaluationResult, home: HomePath?) -> Bool {
        let requests = requests(for: result, reason: .allowed)
        guard let home, requests.isEmpty == false else { return false }
        return UndoHookPoint.keepWholly(requests, home: home)
    }

    /// What the lean list copied before it let `cut` run
    /// (`GatedEvaluate.leanPosture`): the project only where rv can tell
    /// which one it is.
    private func keptFirst(_ cut: EvaluationResult) -> Kept {
        if HostStopList.cantRead(cut), LeanStops.unreadPlace(command.rawValue, cwd: cwd, home: home) != nil { return .project }
        if case .deny(let deny) = cut.decision, LeanStops.copyFirstRules.contains(deny.ruleID) { return .gitWork }
        return .nothing
    }

    private static func isUnread(_ result: EvaluationResult) -> Bool {
        switch result.decision {
        case .allow, .indeterminate(.secretSearchUnfinished): false
        case .indeterminate: true
        case .deny(let deny): BuiltinRule(deny.ruleID) == .unwrapLimited
        }
    }
}
