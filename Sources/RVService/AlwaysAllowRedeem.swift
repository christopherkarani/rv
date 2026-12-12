import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVIPC
import RVPolicy

/// `rv unlock CODE --always` in rvd: the exception it saves comes only from
/// rvd's own memory of the code it issued (the exact command, its folder,
/// its rule), never from the redeeming CLI or the same-user pending file.
///
/// Before any prompt rvd re-checks the stop: the command is evaluated again
/// (spend-free, no grants) and `AlwaysAllowRefusal` decides, together with
/// the rule the code was issued for. Work-losing and shared-branch rules,
/// pinned stops, secrets and rv's own files, unreadable or unfinished
/// checks, and a stop outside a git repository are refused with nothing
/// prompted, saved or planted. After the owner approves, the exception is
/// written first (audited as an allowlist change); only then is the once
/// grant planted, so a write that fails leaves nothing allowed.
enum AlwaysAllowRedeem {
    struct Plan: Sendable, Equatable {
        let entry: AllowlistEntry
        let command: ShellCommand
        let cwd: WorkingDirectory
        let repo: String
        /// What the owner approves (`AllowOncePromptText.alwaysReason`).
        let description: String

        /// The exception's command as `rv allowlist remove` takes it.
        var shownCommand: String? {
            guard case .exactCommand(let view) = entry.selector else { return nil }
            return view.rawValue
        }
    }

    enum Lookup: Sendable, Equatable {
        case refused(AlwaysAllowRefusal)
        case notShowable
        case plan(Plan)
    }

    /// How the approval is recorded on the allowlist change (`authorized_by`).
    static let authorization = "owner (rv unlock --always, checked by rvd)"

    /// The owner-action audit summaries, in order: the exception, then the redeem.
    static let auditSummaries = ["add allowlist exception for an exact command", "redeem allow-once code"]

    static func plan(
        issued: IssuedAllowOnce,
        home: HomeDirectory?,
        now: Date,
        peek: @Sendable (ShellCommand, WorkingDirectory?, Date) async -> EvaluationResult
    ) async -> Lookup {
        guard let raw = issued.command else { return .notShowable }
        if let rule = issued.ruleID, let refused = AlwaysAllowRefusal.refusal(for: rule) {
            return .refused(refused)
        }
        let command = ShellCommand(rawValue: raw)
        let result = await peek(command, issued.cwd, now)
        if let refused = AlwaysAllowRefusal.refusal(for: result) { return .refused(refused) }
        guard let repo = AlwaysAllowScope.repositoryRoot(of: issued.cwd, home: home?.rawValue) else {
            return .refused(.noRepo)
        }
        guard var entry = UnlockReviewRules.allowlistEntry(for: issued, now: now) else { return .notShowable }
        entry.reason = "always allowed in this repo (rv unlock \(issued.code.rawValue) --always)"
        entry.repo = repo
        guard let description = AllowOncePromptText.alwaysReason(
            command: raw, cwd: issued.cwd, repo: repo, ruleID: issued.ruleID, code: issued.code.rawValue)
        else { return .notShowable }
        return .plan(Plan(entry: entry, command: command, cwd: issued.cwd, repo: repo, description: description))
    }

    /// Writes the exception; the seconds it took, or nil when nothing was
    /// written: only an allowlist that (with the blocklist) lets exactly
    /// this command run in the stop's folder is written.
    /// `directory`: the folder rvd reads the allowlist from (its allow-once
    /// store's, `~/.config/rv` in production).
    static func save(_ plan: Plan, directory: URL, now: Date) -> Double? {
        let started = ContinuousClock.now
        let store = AllowlistStore(baseDirectory: directory)
        let blocked = DenylistStore(baseDirectory: directory).loadSnapshot()
        let written = (try? ConfigChangeAudit.$authorization.withValue(authorization) {
            try store.pinExact(plan.entry) { written in
                UnlockReviewRules.covers(written, blocked: blocked, command: plan.command, now: now, cwd: plan.cwd)
            }
        }) ?? false
        guard written else { return nil }
        let took = ContinuousClock.now - started
        return Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
    }
}

/// What rvd found for one redeem request.
enum RedemptionLookup: Equatable {
    /// rvd has nothing it can vouch for: no prompt is shown.
    case notIssued
    /// rvd knows the code but cannot show all of it: no prompt is shown.
    case notShowable
    /// `--always` on a stop it refuses: no prompt is shown.
    case alwaysRefused(AlwaysAllowRefusal)
    /// `always` is the plan for a `--always` request, nil otherwise; the
    /// text is then the always prompt.
    case found(String, redeemed: Bool, always: AlwaysAllowRedeem.Plan?)
}

extension ServiceRuntime {
    /// rvd's own prompt text for this redeem.
    ///
    /// The only source is a code rvd issued, on a hook deny or on an
    /// owner-approved `rv allow-once mint`: rvd kept the exact command text
    /// in memory, and every field of the request must match what it issued.
    /// A row in the same-user pending file that rvd did not issue (written
    /// by the agent, or from before an rvd restart) is not found, whatever
    /// the caller's role: rvd cannot vouch for its text.
    func redemptionDescription(_ params: AttestTTYRedemptionParams) async -> RedemptionLookup {
        guard let issued = await allowOnce.issued(codeHash: params.codeHash.rawValue, now: clock()),
            issued.fingerprint == params.fingerprint, issued.cwd == params.cwd,
            issued.payloadDigest == params.payloadDigest
        else { return .notIssued }
        guard let command = issued.command,
            let text = AllowOncePromptText.reason(
                command: command, cwd: issued.cwd, ruleID: issued.ruleID, code: issued.code.rawValue)
        else { return .notShowable }
        guard params.always == true, issued.redeemed == false else {
            return .found(text, redeemed: issued.redeemed, always: nil)
        }
        switch await AlwaysAllowRedeem.plan(
            issued: issued, home: configHome, now: clock(),
            peek: compileSet.livePeek(store: nil, grants: EphemeralAllowOnceTable()))
        {
        case .refused(let why): return .alwaysRefused(why)
        case .notShowable: return .notShowable
        case .plan(let plan): return .found(plan.description, redeemed: false, always: plan)
        }
    }

    /// Nothing prompted, saved or planted, and why.
    func alwaysRefusal(_ why: AlwaysAllowRefusal) -> IPCResult {
        .attestTTYRedemption(AttestTTYRedemptionReply(planted: false, epoch: grants.epoch.uuidString, alwaysRefused: why))
    }

    /// The owner-action rows for a redeem (and, with `always`, the exception
    /// first). The audit names the redeem, never the command: the audit log
    /// is a same-user file, like the pending file that keeps only its head.
    func auditRedeem(
        always: Bool, approved: Bool, outcome: String, context: AuthenticatedRequestContext
    ) async -> Bool {
        for summary in always ? AlwaysAllowRedeem.auditSummaries : ["redeem allow-once code"] {
            guard await OwnerPresence.audit(
                summary: summary, approved: approved, outcome: outcome, context: context, home: configHome)
            else { return false }
        }
        return true
    }
}
