import Foundation
import RVDomain
import RVEngine

/// The stop for a command that prints a known secret file and never says
/// its name: `grep -rn KEY .` beside a `.env`, `find . -type f | xargs cat`.
/// `cat .env` is stopped by that name; here rv reads which folders the
/// command prints from (`FolderReads`), looks there (`SecretFolderLook`),
/// and stops it when a line it prints holds a secret.
///
/// So the same search runs where no secret file is, and one that finds only
/// `PORT=3000` in a `.env` runs too. One whose folders rv can't look through
/// in time is `secretSearchUnfinished`, which the host's list runs and logs
/// (`HostStopList`).
enum SecretFolderStop {
    /// `result`, or the stop, when the command may still run.
    static func tighten(
        _ result: EvaluationResult, command: ShellCommand, inClaudeShell: Bool = false, secretPaths: SecretPathDecider,
        cwd: WorkingDirectory?
    ) -> EvaluationResult {
        guard mayRun(result), let cwd, let home = secretPaths.home, secretPaths.catalog.rules.isEmpty == false
        else { return result }
        let project = FilesystemLiveProbe.discoverRepositoryRoot(from: cwd.rawValue)?.rawValue
        var place = FolderReads.Place(folder: cwd.rawValue, home: home.rawValue, project: project)
        let deadline = SecretFolderLook.deadline()
        func look() -> SecretFolderLook.Found? {
            FolderReads.prints(by: command, in: place).map {
                SecretFolderLook.find(in: $0, secretPaths: secretPaths, deadline: deadline)
            }
        }
        var found = look()
        if case .secret = found, inClaudeShell, ClaudeShell.hasOwnGrep(home: home) {
            place.hasOwnGrep = true
            found = look()
        }
        let outcome: EvaluationOutcome
        var cause: StopCause?
        switch found {
        case .nothing?:
            return result
        case nil:
            outcome = .indeterminate(.budgetExhausted)
        case .secret(let path, let rule)?:
            let shown = shown(path, cwd: cwd, home: home)
            let deny = Deny(ruleID: RuleID(pack: .coreSecrets, pattern: rule.pattern), reason: UnnamedSecretRead(file: shown).reason)
            outcome = .deny(deny, matched: RuleMatch(
                ruleID: deny.ruleID, severity: .critical, reason: deny.reason, matchedText: shown,
                searchText: result.matchingView.rawValue))
        case .unfinished(let folder)?:
            // A command that stops for another reason keeps that reason:
            // this one, which the host's list runs, must not take its place.
            guard result.decision == .allow else { return result }
            outcome = .indeterminate(.secretSearchUnfinished)
            cause = .content("couldn't look through all of \(shown(folder, cwd: cwd, home: home)) for secret files")
        }
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: outcome, matchingView: result.matchingView, analysis: result.analysis
        ).causedBy(cause))
    }

    /// Another stop is no reason not to look when it can be lifted: by the
    /// lean list (`grep -rn KEY . > /tmp/x`), or by a person who is asked
    /// about the other half of the command.
    private static func mayRun(_ result: EvaluationResult) -> Bool {
        switch result.decision {
        case .allow: true
        case .deny(let deny):
            HostStopList.cantRead(result) || LeanStops.isCuttableRule(deny.ruleID)
                || HookAuthorization.isPinned(result) == false
        case .indeterminate: HostStopList.cantRead(result)
        }
    }

    /// `path` as a person would write it, from the folder the command runs
    /// in or from home.
    private static func shown(_ path: String, cwd: WorkingDirectory, home: HomePath) -> String {
        let text = if path == cwd.rawValue {
            "this folder"
        } else if path.hasPrefix(cwd.rawValue + "/") {
            String(path.dropFirst(cwd.rawValue.count + 1))
        } else if path == home.rawValue || path.hasPrefix(home.rawValue + "/") {
            "~" + path.dropFirst(home.rawValue.count)
        } else {
            path
        }
        return DisplayedText.field(text)
    }
}
