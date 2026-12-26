import Foundation
import RVDomain
import RVEngine
import RVPolicy

extension GatedEvaluate {
    /// What the owner's exception for a rule leaves stopped.
    ///
    /// `rv protect git allow "git push --force"` lets one rule's commands
    /// run. The Policy gate sees only the command's first stop, so on its
    /// own it would release everything chained to it (`git push --force &&
    /// rm -rf ~`). Every other part keeps its own verdict here, a disk or
    /// home wipe is never covered, and an exception held to one project
    /// never covers a force push to `main` or `master`.
    ///
    /// An exception for an exact command names the whole command, and one
    /// for this one call (`rv unlock`) was given for all of it: both stay
    /// as they are.
    func holdingTheRest(
        _ decision: (result: EvaluationResult, override: PolicyOverride), candidate: EvaluationResult,
        request: EvaluationRequest, cwd: WorkingDirectory?, home: HomeDirectory?, now: Date,
        allowlist: @Sendable () -> AllowlistSnapshot, inputs: @Sendable () -> EvaluationInputs
    ) -> (result: EvaluationResult, override: PolicyOverride) {
        guard decision.override == .allowlist, case .deny(let deny) = candidate.decision else { return decision }
        let snapshot = allowlist()
        let named = snapshot.entries.filter { if case .exactCommand = $0.selector { true } else { false } }
        if AllowlistSnapshot(entries: named, blocked: snapshot.blocked).matches(
            ruleID: nil, matchingView: candidate.matchingView, now: now,
            maskedSegments: Normalize.maskedSegments(of: request.command),
            invocationPrefix: Normalize.invocationPrefix(of: request.command), cwd: cwd) {
            return decision
        }
        let command = request.command
        if ObserveCatastrophe.isCatastrophic(candidate, command: command.rawValue, home: home) { return (candidate, .none) }
        func covering(_ rule: RuleID) -> [AllowlistEntry] {
            snapshot.entries.filter { $0.selector == .rule(rule) && $0.isActive(at: now) && $0.holds(in: cwd) }
        }
        let branch = GitLiveProbe.currentBranch(cwd: cwd)
        /// Whether `verdict`, for a command an exception held to this
        /// project covers, reaches a branch others share.
        func reachesShared(_ verdict: EvaluationResult, part: String, entries: [AllowlistEntry]) -> Bool {
            entries.allSatisfy { $0.repo != nil }
                && (verdict.analysis.gitAction?.rewritesSharedBranch(currentBranch: branch) == true || Self.pushesEveryBranch(part))
        }
        let own = covering(deny.ruleID)
        if own.isEmpty == false {
            if reachesShared(candidate, part: command.rawValue, entries: own) { return (candidate, .none) }
            // Nothing else in it to hold.
            if Self.isOnePlainCommand(command.rawValue) { return decision }
        }
        let gathered = inputs()
        guard let read = segmentVerdict(.shell(request, inputs: gathered, isPeek: true), cwd: cwd, home: home, now: now),
              let segments = ObserveFloor.catastropheSegments(command, inTime: { HookCutoff.passed == false })
        else { return (HookCutoff.result, .none) }
        let reader = HostStopList.Reader(cwd: cwd, home: home, segmentVerdict: read, command: command.rawValue,
            typesIntoPrograms: request.agentTypesIntoPrograms)
        /// Whether `verdict`, for one part, still stops.
        func holds(_ verdict: EvaluationResult, part: String) -> Bool {
            if ObserveCatastrophe.isCatastrophic(verdict, command: part, home: home) { return true }
            guard case .deny(let own) = verdict.decision else {
                return verdict.decision != .allow && (gathered.stops != .lean || HostStopList.stops(verdict, part: part, reader: reader))
            }
            let entries = covering(own.ruleID)
            guard entries.isEmpty else { return reachesShared(verdict, part: part, entries: entries) }
            guard gathered.stops == .lean else { return true }
            // A part that would run once a copy is kept has none here.
            switch HostStopList.ruling(verdict, command: ShellCommand(rawValue: part), reader: reader) {
            case .stops: return true
            case .runs(let copies): return copies.isEmpty == false
            }
        }
        for segment in segments where segment != command.rawValue {
            guard HookCutoff.passed == false else { return (HookCutoff.result, .none) }
            let verdict = read(ShellCommand(rawValue: segment))
            if holds(verdict, part: segment) { return (verdict, .none) }
        }
        return decision
    }

    /// One program and plain words: nothing chained, piped, expanded, quoted
    /// or handed to `-exec`, so no second command to look for.
    static func isOnePlainCommand(_ text: String) -> Bool {
        text.contains("exec") == false && text.unicodeScalars.allSatisfy { scalar in
            switch scalar {
            case "a"..."z", "A"..."Z", "0"..."9", " ", "-", "_", ".", "/", ":", "@", "=", "+", ",", "%", "^": true
            default: false
            }
        }
    }

    /// `git push --force --all` (or `--mirror`, `--branches`, and what git
    /// takes for them, `--al`) reaches `main` whatever branch is checked out;
    /// the parsed push names only the current one.
    static func pushesEveryBranch(_ part: String) -> Bool {
        let plain = part.filter { "\"'\\".contains($0) == false }
        return plain.split(whereSeparator: \.isWhitespace).contains { word in
            ["--al", "--mi", "--br"].contains { word.hasPrefix($0) }
        }
    }
}
