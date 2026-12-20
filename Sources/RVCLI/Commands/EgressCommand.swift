import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy

/// Phase 4 review queue surface: blocked network egress becomes scoped
/// proposals, and the human approves or denies them here.
///
/// Reads (`pending`, `show`, `denials`) need nothing. Mutations
/// (`approve`, `deny`) run the review ceremony (TTY, prompt throttle,
/// device-owner authentication, TOCTOU re-read): Touch ID on macOS, the
/// login password verified by rvd on Linux (`CLIOwnerAuth`).
struct Egress: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "egress",
        abstract: "Review blocked network egress and pending network proposals.",
        subcommands: [
            EgressPending.self, EgressShow.self, EgressApprove.self,
            EgressDeny.self, EgressDenials.self,
        ],
        defaultSubcommand: EgressPending.self
    )
}

/// One network proposal as the reviewer sees it.
struct EgressProposalView: Sendable, Equatable, Codable {
    var id: String
    var host: String
    var port: Int
    var state: String
    var reason: String
    var createdAt: Date
    var expiresAt: Date
    /// Approved proposals of the same workspace for the same host
    /// (`EgressReview.related`). This row still needs its own decision.
    var related: [EgressRelatedView] = []
}

/// An approved same-host proposal shown beside a pending one.
struct EgressRelatedView: Sendable, Equatable, Codable {
    var id: String
    var host: String
    var port: Int
}

/// One proxy denial-log line as the reviewer sees it.
struct EgressDenialView: Sendable, Equatable, Codable {
    var host: String
    var port: Int
    var reason: String
    var recordedAt: Date
}

enum EgressReviewError: Error, Sendable, Equatable {
    case unknownProposal
    case notAwaiting(String)
    case notNetworkProposal
    case reasonRequired
    case storeUnavailable
    /// The proposal or the workspace's egress grants moved since the
    /// owner was shown the proposal (`EgressReview`). Review it again.
    case reviewChanged
    /// The approval names no review token: nothing ties it to what the
    /// owner was shown, so it is refused.
    case reviewTokenMissing
}

/// What the owner was shown before approving, which the approval binds.
enum EgressReviewBasis: Sendable, Equatable {
    /// `rv egress approve <id>`: the owner prompt is the display, so the
    /// state read right before the prompt is what the approval binds.
    case ownerPrompt
    /// `rv tui`: the review pane showed the proposal earlier with this
    /// token. Nil (the pane bound nothing) is refused.
    case shown(EgressReviewToken?)
}

enum EgressReviewRun {
    static func store(home: HomeDirectory) -> PendingApprovalStore {
        PendingApprovalStore.makeLive(home: home)
    }

    /// Awaiting network proposals, oldest first.
    static func pending(
        store: PendingApprovalStore,
        now: Date
    ) async throws -> [EgressProposalView] {
        let records: [PendingApproval]
        do {
            records = try await store.records(now: now)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        return records.compactMap { record -> EgressProposalView? in
            guard case .awaitingHuman = record.state else { return nil }
            return view(for: record, in: records)
        }
        .sorted(by: { $0.createdAt < $1.createdAt })
    }

    /// Awaiting network proposals, oldest first, each with the review
    /// token for the state it is shown in. One store snapshot feeds both,
    /// so the token binds exactly what the view displays.
    static func pendingReviews(
        store: PendingApprovalStore,
        now: Date
    ) async throws -> [(view: EgressProposalView, token: EgressReviewToken)] {
        let records: [PendingApproval]
        do {
            records = try await store.records(now: now)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        return records.compactMap { record -> (view: EgressProposalView, token: EgressReviewToken)? in
            guard let view = view(for: record, in: records),
                let token = EgressReview.token(for: record.id, in: records)
            else { return nil }
            return (view, token)
        }
        .sorted(by: { $0.view.createdAt < $1.view.createdAt })
    }

    static func reviewChangedText(id: String) -> String {
        let id = DisplayedText.field(id)
        return "egress grants changed since you reviewed this; run rv egress approve \(id) again"
    }

    static func reviewTokenMissingText(id: String) -> String {
        let id = DisplayedText.field(id)
        return "nothing binds this approval to what you reviewed; run rv egress approve \(id) again"
    }

    static func view(for record: PendingApproval) -> EgressProposalView? {
        guard let rule = EgressProposal.rule(for: record) else { return nil }
        return EgressProposalView(
            id: record.id.rawValue,
            host: rule.host,
            port: rule.port,
            state: stateText(record.state),
            reason: record.reason.rawValue,
            createdAt: record.createdAt,
            expiresAt: record.expiresAt
        )
    }

    /// `view(for:)` plus the approvals it relates to, from the same
    /// `records` snapshot that any review token for it is drawn from.
    static func view(for record: PendingApproval, in records: [PendingApproval]) -> EgressProposalView? {
        guard var view = view(for: record) else { return nil }
        view.related = EgressReview.related(to: record.id, in: records).map {
            EgressRelatedView(id: $0.id.rawValue, host: $0.rule.host, port: $0.rule.port)
        }
        return view
    }

    /// One proposal for `rv egress show`, any state.
    static func showView(id: ApprovalID, store: PendingApprovalStore, now: Date) async throws -> EgressProposalView {
        let records: [PendingApproval]
        do {
            records = try await store.records(now: now)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        guard let record = records.first(where: { $0.id == id }) else {
            throw EgressReviewError.unknownProposal
        }
        guard let view = view(for: record, in: records) else {
            throw EgressReviewError.notNetworkProposal
        }
        return view
    }

    static func relatedText(_ related: EgressRelatedView) -> String {
        "related approved \(DisplayedText.field(related.host)):\(related.port) (\(DisplayedText.field(related.id)))"
    }

    static func stateText(_ state: PendingApprovalState) -> String {
        switch state {
        case .awaitingHuman:
            return "awaiting-human"
        case .resolved(let resolution):
            return "resolved-\(resolution.decision.rawValue)"
        case .consumed(let resolution, _):
            return "consumed-\(resolution.decision.rawValue)"
        case .expired:
            return "expired"
        case .canceled:
            return "canceled"
        case .timedOut(let ending):
            return "timed-out-\(ending.policy.rawValue)"
        }
    }

    /// Last proxy-accepted live set, or nil when the supervisor has
    /// not reported (missing or corrupt file). Display only: unknown
    /// never fails the command and never reads as denied.
    static func loadedSnapshot(configDirectory: URL) -> EgressLoadedSnapshot? {
        let url = RVPolicyPaths.egressLoadedSnapshotFile(inConfigDir: configDirectory)
        guard let data = FileManager.default.contents(atPath: url.path) else { return nil }
        return EgressLoadedSnapshot.parse(data)
    }

    static func prettyPending(
        _ views: [EgressProposalView], loaded: EgressLoadedSnapshot? = nil
    ) -> String {
        var lines: [String]
        if views.isEmpty {
            lines = ["No pending network proposals."]
        } else {
            lines = ["ID  HOST:PORT  STATE  EXPIRES"]
            for view in views {
                lines.append(
                    "\(DisplayedText.field(view.id))  \(DisplayedText.field(view.host)):\(view.port)  \(view.state)  \(view.expiresAt)"
                )
                lines += view.related.map { "  \(relatedText($0))" }
            }
        }
        lines.append(loadedFooter(loaded))
        return lines.joined(separator: "\n") + "\n"
    }

    static func loadedFooter(_ loaded: EgressLoadedSnapshot?) -> String {
        guard let loaded else {
            return "network rules in use: not reported yet (a sandboxed workspace session reports them once it runs)"
        }
        let rules = loaded.rules.count == 1 ? "1 rule" : "\(loaded.rules.count) rules"
        let approvals =
            loaded.approvalIDs.count == 1
            ? "1 approval" : "\(loaded.approvalIDs.count) approvals"
        return
            "loaded generation \(loaded.generation): \(rules) (\(approvals)) as of \(loaded.updatedAt)"
    }

    // REQ-T7 named divergence: egress robot output gains scalar escaping.
    static func robot(_ views: [EgressProposalView]) throws -> String {
        try RobotJSON.encode(views, options: .compactISO8601)
    }

    struct ShowSnapshot: Sendable, Equatable, Codable {
        var proposal: EgressProposalView
        var rejectionReason: String?
        var loaded: EgressLoadedView?
    }

    struct EgressLoadedView: Sendable, Equatable, Codable {
        var generation: UInt64
        var ruleLoaded: Bool
        var rulesLoaded: Int
        var asOf: Date
    }

    static func robotShow(
        _ view: EgressProposalView,
        rejectionReason: String?,
        loaded: EgressLoadedSnapshot? = nil
    ) throws -> String {
        try RobotJSON.encode(
            ShowSnapshot(
                proposal: view, rejectionReason: rejectionReason,
                loaded: loadedView(for: view, loaded: loaded)),
            options: .compactISO8601)
    }

    static func prettyShow(
        _ view: EgressProposalView, rejectionReason: String?,
        loaded: EgressLoadedSnapshot? = nil
    ) -> String {
        var text =
            "proposal \(DisplayedText.field(view.id))\n  egress \(DisplayedText.field(view.host)):\(view.port)\n  state \(view.state)\n"
            + "  reason \(DisplayedText.field(view.reason))\n  created \(view.createdAt)\n  expires \(view.expiresAt)\n"
        if let rejectionReason {
            text += "  rejection-reason \(DisplayedText.field(rejectionReason))\n"
        }
        for related in view.related {
            text += "  \(relatedText(related))\n"
        }
        text += "  \(loadedLine(for: view, loaded: loaded))\n"
        return text
    }

    static func loadedView(
        for view: EgressProposalView, loaded: EgressLoadedSnapshot?
    ) -> EgressLoadedView? {
        guard let loaded else { return nil }
        return EgressLoadedView(
            generation: loaded.generation,
            ruleLoaded: loaded.rules.contains { $0.host == view.host && $0.port == view.port },
            rulesLoaded: loaded.rules.count,
            asOf: loaded.updatedAt
        )
    }

    static func loadedLine(for view: EgressProposalView, loaded: EgressLoadedSnapshot?) -> String {
        guard let status = loadedView(for: view, loaded: loaded) else {
            return "loaded unknown"
        }
        return "loaded \(status.ruleLoaded ? "yes" : "no") (generation \(status.generation))"
    }

    /// Parse `egress-denials.jsonl` text into views, newest last. Corrupt
    /// lines drop (the log is display, never authority).
    static func parseDenialsLog(_ text: String) -> [EgressDenialView] {
        // String-or-number tolerant: the writer stringifies port/at today,
        // but a future numeric emission must not drop every line into
        // "no denials recorded".
        func stringField(_ json: [String: Any], _ key: String) -> String? {
            json[key] as? String
        }
        func intField(_ json: [String: Any], _ key: String) -> Int? {
            if let number = json[key] as? NSNumber { return number.intValue }
            if let string = json[key] as? String { return Int(string) }
            return nil
        }
        func doubleField(_ json: [String: Any], _ key: String) -> Double? {
            if let number = json[key] as? NSNumber { return number.doubleValue }
            if let string = json[key] as? String { return Double(string) }
            return nil
        }
        var views: [EgressDenialView] = []
        for line in text.split(separator: "\n") {
            guard let data = String(line).data(using: .utf8),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let host = stringField(json, "host"),
                let port = intField(json, "port"),
                let reason = stringField(json, "reason"),
                let at = doubleField(json, "recordedAt")
            else {
                continue
            }
            views.append(
                EgressDenialView(
                    host: host,
                    port: port,
                    reason: reason,
                    recordedAt: Date(timeIntervalSince1970: at)
                )
            )
        }
        return views
    }

    static func prettyDenials(_ views: [EgressDenialView]) -> String {
        if views.isEmpty {
            return "No recorded egress denials.\n"
        }
        return views.map { "\(DisplayedText.field($0.host)):\($0.port)  \(DisplayedText.field($0.reason))  \($0.recordedAt)" }
            .joined(separator: "\n") + "\n"
    }

    static func robotDenials(_ views: [EgressDenialView]) throws -> String {
        try RobotJSON.encode(views, options: .compactISO8601)
    }

    /// Device-owner prompt naming the exact grant. The host plus port
    /// alone fully specify a network approval (no hidden payload).
    /// Non-web ports are flagged in the prompt: a live rule may name any
    /// port, and approving SSH/SMTP-shaped egress should never read like
    /// approving ordinary HTTPS.
    static func approveReason(host: String, port: Int) -> String {
        let marker = (port == 80 || port == 443) ? "" : " (non-web port)"
        return "let boxes reach \(host)\(port == 443 ? "" : ":\(port)")\(marker)"
    }

    static func denyReason(host: String, port: Int) -> String {
        "block boxes from reaching \(host)\(port == 443 ? "" : ":\(port)")"
    }

    /// TOCTOU bind: the re-read row must equal the reviewed row in full
    /// (terms included — expiry, continuation, timeout policy), not just
    /// identity fields, and still await a human. Any drift fails closed.
    static func reviewUnchanged(before: PendingApproval, after: PendingApproval) -> Bool {
        guard before == after else { return false }
        guard case .awaitingHuman = after.state else { return false }
        return true
    }

    /// Reserve from the shared LA-prompt budget (same file the allow-once
    /// ceremony spends from) so a pty agent cannot spam Touch ID through
    /// egress review either. Exhaustion fails closed as `.throttled`.
    static func reserveLAPrompt(store: PendingApprovalStore, now: Date) async throws {
        let budget = AllowOnceStore(baseDirectory: store.baseDirectory)
        guard await budget.reserveLAPrompt(now: now) else {
            throw AllowOnceAuthError.throttled
        }
    }

    /// Map a resolve-CAS failure: binding/state losses mean the proposal
    /// changed under review (retry), never a store outage.
    static func mapResolveError(_ error: Error) -> Error {
        // An unrecorded review keeps its own line and exit code.
        if error is ConfigChangeUnrecorded { return error }
        // A refused review binding keeps its own wording.
        if error is EgressReviewError { return error }
        guard let pending = error as? PendingApprovalError else {
            return EgressReviewError.storeUnavailable
        }
        switch pending {
        case .fingerprintMismatch, .identityMismatch, .continuationMismatch,
            .alreadyResolved, .alreadyConsumed, .expired, .canceled, .timedOut,
            .notFound:
            return AllowOnceError.redemptionChanged
        case .invalidRequest, .duplicateID, .notResolved, .encodeFailed,
            .lockFailed, .storeFull:
            return EgressReviewError.storeUnavailable
        }
    }

    /// Approve ceremony. Order mirrors the allow-once redeem tripwire:
    /// gates, pre-LA load, device-owner authentication, re-read plus
    /// compare, resolve CAS. No auto-approve path exists.
    ///
    /// Review binding (`EgressReview`): the pre-LA load also yields the
    /// review token for the state the owner is shown (`basis`), and the
    /// resolve CAS re-checks it under the store lock. A grant landing in
    /// between refuses the approval (`reviewChanged`).
    static func approve(
        id: ApprovalID,
        basis: EgressReviewBasis = .ownerPrompt,
        tty: TTYCapability,
        robot: Bool,
        store: PendingApprovalStore,
        now: Date,
        refreshedNow: @Sendable () -> Date = { Date() },
        whilePrompted: @Sendable () async -> Void = {}
    ) async throws -> EgressProposalView {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        guard robot == false else { throw AllowOnceError.robotRefused }
        if case .shown(nil) = basis { throw EgressReviewError.reviewTokenMissing }
        let (before, current) = try await loadReview(id: id, store: store, now: now)
        if case .shown(let shown) = basis, shown != current {
            throw EgressReviewError.reviewChanged
        }
        guard let rule = EgressProposal.rule(for: before) else {
            throw EgressReviewError.notNetworkProposal
        }
        // Before the prompt: the owner is never asked to approve what the
        // ceiling forbids. An unreadable ceiling refuses too.
        try PolicyCeilingStore(configDirectory: store.baseDirectory).load()?
            .requireEgress(host: rule.host, port: rule.port)
        try await reserveLAPrompt(store: store, now: now)
        let authorization = try await CLIOwnerAuth.requireAuthenticated(
            reason: approveReason(host: rule.host, port: rule.port)
        )
        // Test seam: what other writers do while the owner reads the prompt.
        await whilePrompted()
        // Fresh stamp after the prompt: expiry/sweep on re-read and
        // resolve must judge the row as of now, not as of command start.
        let afterNow = refreshedNow()
        let after: PendingApproval
        do {
            after = try await store.load(id: id, now: afterNow)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        guard reviewUnchanged(before: before, after: after) else {
            throw AllowOnceError.redemptionChanged
        }
        let resolved: PendingApproval
        do {
            let event = reviewEvent(id: id, rule: rule, decision: "allow-once", authorization: authorization)
            resolved = try await ConfigChangeAudit.commitAwaiting(event, configDirectory: store.baseDirectory) {
                // A refused review throws, so the audit records the
                // loosening as failed instead of as applied.
                let bound = try await store.resolve(
                    id: id,
                    decision: .allowOnce,
                    fingerprint: after.fingerprint,
                    identity: after.identity,
                    now: afterNow,
                    onlyIf: { EgressReview.token(for: id, in: $0) == current }
                )
                guard let bound else { throw EgressReviewError.reviewChanged }
                return bound
            }
        } catch {
            throw mapResolveError(error)
        }
        guard let view = view(for: resolved) else {
            throw EgressReviewError.notNetworkProposal
        }
        return view
    }

    /// `config.changed` (`egress.rule`) for one reviewed network proposal,
    /// recorded write-ahead of the resolve: a review the audit log cannot
    /// hold is not resolved (the proposal stays pending, which denies).
    /// Host, port and approval id; never the deny reason's free text.
    static func reviewEvent(id: ApprovalID, rule: LiveNetworkRule, decision: String, authorization: String) -> AuditEvent {
        // A deny only tightens; an allow-once grants.
        ConfigChangeAudit.setting(
            "egress.rule", from: "proposed", to: decision, direction: decision == "deny" ? .tightening : .loosening,
            detail: [
                "host": rule.host, "port": String(rule.port), "approval": id.rawValue,
                "authorized_by": authorization,
            ])
    }

    /// Deny ceremony: same gates as approve, plus a required human reason
    /// that the rejection carries for later review.
    static func deny(
        id: ApprovalID,
        reason: String,
        tty: TTYCapability,
        robot: Bool,
        store: PendingApprovalStore,
        now: Date,
        refreshedNow: @Sendable () -> Date = { Date() }
    ) async throws -> EgressProposalView {
        guard allowsInteractiveAllowOnce(tty) else { throw AllowOnceError.ttyRequired }
        guard robot == false else { throw AllowOnceError.robotRefused }
        guard PendingApprovalStore.canonicalRejectionReason(reason) != nil else {
            throw EgressReviewError.reasonRequired
        }
        let before = try await loadAwaitingNetworkProposal(id: id, store: store, now: now)
        guard let rule = EgressProposal.rule(for: before) else {
            throw EgressReviewError.notNetworkProposal
        }
        try await reserveLAPrompt(store: store, now: now)
        let authorization = try await CLIOwnerAuth.requireAuthenticated(
            reason: denyReason(host: rule.host, port: rule.port)
        )
        let afterNow = refreshedNow()
        let after: PendingApproval
        do {
            after = try await store.load(id: id, now: afterNow)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        guard reviewUnchanged(before: before, after: after) else {
            throw AllowOnceError.redemptionChanged
        }
        let resolved: PendingApproval
        do {
            let event = reviewEvent(id: id, rule: rule, decision: "deny", authorization: authorization)
            resolved = try await ConfigChangeAudit.commitAwaiting(event, configDirectory: store.baseDirectory) {
                try await store.resolveWithReason(
                    id: id,
                    decision: .deny,
                    fingerprint: after.fingerprint,
                    identity: after.identity,
                    reason: reason,
                    now: afterNow
                )
            }
        } catch PendingApprovalError.invalidRequest {
            throw EgressReviewError.reasonRequired
        } catch {
            throw mapResolveError(error)
        }
        guard let view = view(for: resolved) else {
            throw EgressReviewError.notNetworkProposal
        }
        return view
    }

    /// The one human approve door. `rv egress approve` and the `rv tui`
    /// review pane both enter here, so neither can skip any gate of
    /// `approve` (TTY, robot, throttle, device-owner authentication, which
    /// rvd verifies on Linux, and the re-read).
    static func ownerApprove(
        id: ApprovalID,
        basis: EgressReviewBasis = .ownerPrompt,
        ctx: CommandContext
    ) async throws -> EgressProposalView {
        try await approve(
            id: id,
            basis: basis,
            tty: ctx.tty,
            robot: ctx.explicitRobot,
            store: store(home: try ctx.requireHome()),
            now: Date()
        )
    }

    /// The one human deny door; see `ownerApprove`.
    static func ownerDeny(id: ApprovalID, reason: String, ctx: CommandContext) async throws -> EgressProposalView {
        try await deny(
            id: id,
            reason: reason,
            tty: ctx.tty,
            robot: ctx.explicitRobot,
            store: store(home: try ctx.requireHome()),
            now: Date()
        )
    }

    /// The awaiting network proposal plus its review token, from one
    /// store snapshot. Same refusals as `loadAwaitingNetworkProposal`.
    static func loadReview(
        id: ApprovalID,
        store: PendingApprovalStore,
        now: Date
    ) async throws -> (record: PendingApproval, token: EgressReviewToken) {
        let records: [PendingApproval]
        do {
            records = try await store.records(now: now)
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        guard let record = records.first(where: { $0.id == id }) else {
            throw EgressReviewError.unknownProposal
        }
        guard EgressProposal.isNetworkProposal(record) else {
            throw EgressReviewError.notNetworkProposal
        }
        guard case .awaitingHuman = record.state else {
            throw EgressReviewError.notAwaiting(stateText(record.state))
        }
        // Unreachable for an awaiting network row; refuse rather than
        // approve unbound.
        guard let token = EgressReview.token(for: id, in: records) else {
            throw EgressReviewError.reviewTokenMissing
        }
        return (record, token)
    }

    static func loadAwaitingNetworkProposal(
        id: ApprovalID,
        store: PendingApprovalStore,
        now: Date
    ) async throws -> PendingApproval {
        let record: PendingApproval
        do {
            record = try await store.load(id: id, now: now)
        } catch PendingApprovalError.notFound {
            throw EgressReviewError.unknownProposal
        } catch {
            throw EgressReviewError.storeUnavailable
        }
        guard EgressProposal.isNetworkProposal(record) else {
            throw EgressReviewError.notNetworkProposal
        }
        guard case .awaitingHuman = record.state else {
            throw EgressReviewError.notAwaiting(stateText(record.state))
        }
        return record
    }
}

struct EgressPending: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "pending",
        abstract: "List network proposals awaiting a human."
    )

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "egress pending", format: format)
        do {
            let home = try ctx.requireHome()
            let views = try await EgressReviewRun.pending(
                store: EgressReviewRun.store(home: home),
                now: Date()
            )
            if ctx.explicitRobot {
                do {
                    ctx.writeStdout(try EgressReviewRun.robot(views) + "\n")
                } catch {
                    try ctx.fail("rv egress pending: encode failed\n")
                }
            } else {
                let loaded = EgressReviewRun.loadedSnapshot(
                    configDirectory: RVPolicyPaths.configDirectory(home: home))
                ctx.writeStdout(EgressReviewRun.prettyPending(views, loaded: loaded))
            }
        } catch {
            try ctx.failOwnerGate(error, command: "egress pending", subject: .proposal)
        }
    }
}

struct EgressShow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Show one network proposal, including any rejection reason."
    )

    @Argument(help: "Proposal id from rv egress pending.")
    var id: String

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "egress show", format: format)
        let home = try ctx.requireHome()
        let store = EgressReviewRun.store(home: home)
        let view: EgressProposalView
        do {
            view = try await EgressReviewRun.showView(id: ApprovalID(rawValue: id), store: store, now: Date())
        } catch EgressReviewError.unknownProposal {
            try ctx.fail("rv egress show: unknown proposal\n", exitCode: 2)
        } catch EgressReviewError.notNetworkProposal {
            try ctx.fail("rv egress show: not a network proposal\n", exitCode: 2)
        } catch {
            try ctx.fail("rv egress show: store unavailable\n", exitCode: 2)
        }
        let rejection = await store.rejectionReason(for: ApprovalID(rawValue: view.id))
        let loaded = EgressReviewRun.loadedSnapshot(
            configDirectory: RVPolicyPaths.configDirectory(home: home))
        if ctx.explicitRobot {
            do {
                ctx.writeStdout(
                    try EgressReviewRun.robotShow(
                        view, rejectionReason: rejection, loaded: loaded) + "\n"
                )
            } catch {
                try ctx.fail("rv egress show: encode failed\n")
            }
        } else {
            ctx.writeStdout(
                EgressReviewRun.prettyShow(view, rejectionReason: rejection, loaded: loaded))
        }
    }
}

struct EgressApprove: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "approve",
        abstract: "Approve one network proposal (asks for owner authentication)."
    )

    @Argument(help: "Proposal id from rv egress pending.")
    var id: String

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "egress approve", format: format)
        do {
            let view = try await EgressReviewRun.ownerApprove(id: ApprovalID(rawValue: id), ctx: ctx)
            ctx.writeStdout(
                "approved \(DisplayedText.field(view.host)):\(view.port) (live within seconds; no restart)\n"
            )
        } catch EgressReviewError.unknownProposal {
            try ctx.fail("rv egress approve: unknown proposal\n", exitCode: 2)
        } catch EgressReviewError.notNetworkProposal {
            try ctx.fail("rv egress approve: not a network proposal\n", exitCode: 2)
        } catch EgressReviewError.notAwaiting(let state) {
            try ctx.fail("rv egress approve: proposal is \(state)\n", exitCode: 2)
        } catch EgressReviewError.reviewChanged {
            try ctx.fail("rv egress approve: \(EgressReviewRun.reviewChangedText(id: id))\n", exitCode: 2)
        } catch EgressReviewError.reviewTokenMissing {
            try ctx.fail("rv egress approve: \(EgressReviewRun.reviewTokenMissingText(id: id))\n", exitCode: 2)
        } catch let error as PolicyCeilingError {
            try ctx.fail("rv egress approve: refused: \(error.refusal)\n", exitCode: 2)
        } catch {
            try ctx.failOwnerGate(error, command: "egress approve", subject: .proposal)
        }
    }
}

struct EgressDeny: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "deny",
        abstract: "Deny one network proposal with a reason."
    )

    @Argument(help: "Proposal id from rv egress pending.")
    var id: String

    @Option(name: .long, help: "Why this egress is denied (required).")
    var reason: String?

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "egress deny", format: format)
        guard let reason, reason.isEmpty == false else {
            try ctx.fail("rv egress deny: --reason is required\n", exitCode: ExitStatus.usage.rawValue)
        }
        do {
            let view = try await EgressReviewRun.ownerDeny(
                id: ApprovalID(rawValue: id), reason: reason, ctx: ctx
            )
            ctx.writeStdout("denied \(DisplayedText.field(view.host)):\(view.port)\n")
        } catch EgressReviewError.reasonRequired {
            try ctx.fail(
                "rv egress deny: --reason is required (one line, 500 chars)\n",
                exitCode: 2
            )
        } catch EgressReviewError.unknownProposal {
            try ctx.fail("rv egress deny: unknown proposal\n", exitCode: 2)
        } catch EgressReviewError.notNetworkProposal {
            try ctx.fail("rv egress deny: not a network proposal\n", exitCode: 2)
        } catch EgressReviewError.notAwaiting(let state) {
            try ctx.fail("rv egress deny: proposal is \(state)\n", exitCode: 2)
        } catch {
            try ctx.failOwnerGate(error, command: "egress deny", subject: .proposal)
        }
    }
}

struct EgressDenials: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "denials",
        abstract: "Show recent proxy denials (policy blocks become proposals)."
    )

    @Option(name: .long, help: "Maximum rows to show.")
    var limit: Int = 20

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "egress denials", format: format)
        guard limit > 0 else {
            try ctx.fail("rv egress denials: --limit must be positive\n", exitCode: ExitStatus.usage.rawValue)
        }
        let home = try ctx.requireHome()
        let url = RVPolicyPaths.configDirectory(home: home)
            .appendingPathComponent("egress-denials.jsonl", isDirectory: false)
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let views = Array(EgressReviewRun.parseDenialsLog(text).suffix(limit))
        if ctx.explicitRobot {
            do {
                ctx.writeStdout(try EgressReviewRun.robotDenials(views) + "\n")
            } catch {
                try ctx.fail("rv egress denials: encode failed\n")
            }
        } else {
            ctx.writeStdout(EgressReviewRun.prettyDenials(views))
        }
    }
}
