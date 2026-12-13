import Foundation
import RVDomain
import RVIPC
import RVPolicy
import RVIsolation

/// F2 seam of K2: the menu bar's answer to an agent's loosen proposal.
///
/// Same shape as the unlock review (list / bind / complete / release over
/// a challenge rvd retains, bound to one authenticated operator-UI
/// connection), but what is under review is one stored loosen proposal and
/// the effect is exactly `rv proposals approve`'s: `LoosenProposalService`
/// re-reads the stored row against the hash bound at bind, writes the same
/// `owner.action` row the CLI path writes (summary
/// `LoosenProposalService.prompt(for:)`), and applies the change through
/// the same `LoosenApplier`, so `config.changed` carries the same row with
/// the menu bar named as the authority. Nothing the UI sends shapes what is
/// applied: it names a proposal and a challenge, never a change.
///
/// Approve needs the device owner's fresh authentication, reported by the
/// pinned operator UI for one bound challenge, over a reason rvd built
/// (`ProposalReviewRules.promptText`). A declined prompt is audited and
/// counts toward the owner-check lockout the terminal and the unlock sheet
/// share. Reject needs no prompt and loosens nothing; it is audited.
///
/// rvd's own `raisesOwnerPrompt` gate (the CLI's path) is untouched: this
/// is a separate request key on the operator-UI bridge.
enum ProposalReviewLimits {
    static let challengeLifetime: TimeInterval = 5 * 60
    /// Most rows one list reply carries; the rest are counted, not sent.
    static let listCap = 20
    /// How long an expired proposal stays on the list (as expired, never
    /// approvable) after it ran out of time.
    static let expiredShownFor: TimeInterval = 60 * 60
    /// The longest `from` label a list row carries.
    static let fromScalars = 40
}

enum ProposalReviewError: Error, Sendable, Equatable {
    /// No stored proposal by this id, or no live challenge with these ids.
    case unknownProposal
    /// Held by another connection.
    case notReviewable
    /// The approval could not be written to the audit log.
    case notRecorded
}

/// The pure rules of a proposal review.
enum ProposalReviewRules {
    /// When `record` runs out of time (`LoosenProposalLedger.lifetime`).
    static func expiresAt(_ record: LoosenProposal) -> Date {
        record.createdAt.addingTimeInterval(LoosenProposalLedger.lifetime)
    }

    /// Whether `record` belongs on the list at `now`: waiting, or expired
    /// within `expiredShownFor`.
    static func listed(_ record: LoosenProposal, now: Date) -> Bool {
        switch record.status {
        case .pending: true
        case .expired: now.timeIntervalSince(expiresAt(record)) < ProposalReviewLimits.expiredShownFor
        case .approved, .rejected: false
        }
    }

    /// rv's short words for the kind. Never agent text: only ids rvd
    /// checked when it was filed, escaped.
    static func title(_ change: PolicyLoosen) -> String {
        switch change {
        case .allowRule(let rule, _): "allow rule \(DisplayedText.approvalField(rule))"
        case .allowCommand: "allow an exact command"
        case .safetyNormal: "set safety to normal"
        case .packOff(let pack): "turn off pack \(DisplayedText.approvalField(pack))"
        case .packsOff(let packs): "turn off \(packs.count) packs"
        }
    }

    /// Every pack that goes off, by exact id, as filed.
    static func packs(_ change: PolicyLoosen) -> [String] {
        switch change {
        case .packOff(let pack): [DisplayedText.approvalField(pack)]
        case .packsOff(let packs): packs.map(DisplayedText.approvalField)
        case .allowRule, .allowCommand, .safetyNormal: []
        }
    }

    /// The check words of the proposal's fingerprint, as `rv proposals
    /// <id>` prints them.
    static func checkWords(_ record: LoosenProposal) -> String? {
        CheckWords.line(forFingerprint: record.fingerprint)
    }

    /// Whether the row can still be answered at all (approve or deny):
    /// waiting, and its content still hashes to what rvd recorded.
    static func answerable(_ record: LoosenProposal) -> Bool {
        record.status == .pending && record.currentHash == record.contentHash
    }

    /// rv's words for the whole change, escaped, never cut.
    static func looser(_ record: LoosenProposal) -> String {
        DisplayedText.approvalField(record.change.looser)
    }

    /// Whether the Touch ID reason would have to cut the change. A cut
    /// reason could hide the end of it, so the menu bar never approves
    /// such a row (as unlock never approves a command too long to show).
    static func tooLongToApprove(_ record: LoosenProposal) -> Bool {
        LoosenProposalService.fitted(record) != looser(record)
    }

    /// rvd's Touch ID reason for approving: the check words, then the
    /// words of the CLI's own prompt (what gets looser, whole, and the
    /// fingerprint). Nil unless the row is answerable and its change fits
    /// the prompt whole.
    static func promptText(_ record: LoosenProposal) -> String? {
        guard answerable(record), !tooLongToApprove(record), let words = checkWords(record) else { return nil }
        return "approve rv proposal \(record.id), check words \(words): "
            + "\(looser(record)) [\(record.fingerprint)]"
    }

    static func status(_ record: LoosenProposal, bound: Bool, lockedOut: Bool) -> UIProposalStatus {
        switch record.status {
        case .pending:
            guard record.currentHash == record.contentHash else { return .changed }
            return lockedOut ? .lockedOut : bound ? .awaitingAuthentication : .waiting
        case .approved: return .approved
        case .rejected: return .rejected
        case .expired: return .expired
        }
    }

    /// A list row: id, who, rv's title, expiry. No change text, folder or
    /// agent words.
    static func summary(_ record: LoosenProposal) -> UIProposalSummaryDTO {
        UIProposalSummaryDTO(
            id: record.id, from: record.from.map(short), title: title(record.change),
            status: status(record, bound: false, lockedOut: false), expiresWall: expiresAt(record))
    }

    /// The trusted projection of one stored row for the sheet.
    static func item(
        _ record: LoosenProposal, bound: Bool, lockedOut: Bool, answeredBefore: Bool = false
    ) -> UIProposalItemDTO {
        UIProposalItemDTO(
            id: record.id, fingerprint: record.fingerprint,
            from: record.from.map(DisplayedText.approvalField),
            cwd: record.cwd.map(DisplayedText.approvalField),
            looser: looser(record),
            packs: packs(record.change),
            agentSays: record.change.reason.map(DisplayedText.approvalField),
            promptText: lockedOut ? nil : promptText(record),
            status: status(record, bound: bound, lockedOut: lockedOut),
            createdWall: record.createdAt, expiresWall: expiresAt(record),
            tooLongToApprove: tooLongToApprove(record),
            answeredBefore: record.status == .pending && answeredBefore)
    }

    /// What the sheet shows after rvd's decision.
    static func status(after reply: DecideProposalReply, id: ProposalID) -> UIProposalStatusDTO? {
        let status: UIProposalStatus
        var problem: String?
        switch reply.outcome {
        case .approved: status = .approved
        case .rejected: status = .rejected
        case .notPending: status = reply.proposal?.status == .expired ? .expired : .alreadyDecided
        case .changed: status = .changed
        case .applyFailed, .invalid:
            status = .applyFailed
            problem = reply.problem.map(DisplayedText.approvalField)
        case .notFound, .unavailable: status = .unknown
        case .ownerRefused: return nil
        }
        return UIProposalStatusDTO(id: id, status: status, problem: problem)
    }

    private static func short(_ text: String) -> String {
        let escaped = DisplayedText.approvalField(text)
        guard escaped.unicodeScalars.count > ProposalReviewLimits.fromScalars else { return escaped }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: escaped.unicodeScalars.prefix(ProposalReviewLimits.fromScalars - 1))
        return String(scalars) + "…"
    }
}

actor ProposalReviewCeremonyService {
    struct Challenge: Sendable, Equatable {
        let id: UUID
        let proposal: ProposalID
        /// The stored row's hash at bind: a decision applies only while
        /// the row still hashes to it.
        let contentHash: String
        /// The CLI's decline summary for the row bound here, for the audit.
        let declineSummary: String
        let approveSummary: String
        /// False when the change is too long for a whole Touch ID reason:
        /// the challenge can only deny.
        let approvable: Bool
        let uiConnection: AuthenticatedOperatorUIConnectionID
        let issuedWall: Date
        let expiresWall: Date
    }

    private let proposals: LoosenProposalService
    private let audit: @Sendable (_ summary: String, _ approved: Bool, _ outcome: String, _ context: AuthenticatedRequestContext)
        async -> Bool
    private let presence: UnlockReviewPresence
    private let clock: @Sendable () -> Date
    private var challenges: [ProposalID: Challenge] = [:]
    /// Content hashes rvd has seen answered or expired, in memory only, so
    /// a row flipped back to waiting is marked as answered before.
    private var answeredHashes: Set<String> = []
    private static let answeredHashesCap = 4096

    init(
        proposals: LoosenProposalService,
        recorder: UnlockReviewRecorder,
        presence: UnlockReviewPresence,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.proposals = proposals
        self.audit = recorder.audit
        self.presence = presence
        self.clock = clock
    }

    /// Waiting proposals and those expired within the hour, oldest first,
    /// as rows only (at most `listCap`; the rest counted).
    func list() async -> UIProposalListDTO {
        prune()
        let now = clock()
        let rows = observe(await proposals.records(now: now) ?? []).filter { ProposalReviewRules.listed($0, now: now) }
            .sorted { $0.createdAt != $1.createdAt ? $0.createdAt < $1.createdAt : $0.id.number < $1.id.number }
        let shown = rows.prefix(ProposalReviewLimits.listCap)
        return UIProposalListDTO(items: shown.map(ProposalReviewRules.summary), omitted: rows.count - shown.count)
    }

    /// Opens one review on one UI connection. A proposal that can no
    /// longer be answered (expired, decided, edited) comes back with no
    /// challenge and no prompt. Re-binding from the same connection
    /// resumes the live challenge; another connection is refused while one
    /// holds it. Binding never authenticates or applies.
    func bind(
        id: ProposalID, uiConnection: AuthenticatedOperatorUIConnectionID
    ) async throws(ProposalReviewError) -> UIProposalChallengeBundleDTO {
        prune()
        let now = clock()
        guard let record = observe(await proposals.records(now: now) ?? []).last(where: { $0.id == id }) else {
            challenges.removeValue(forKey: id)
            throw .unknownProposal
        }
        let lockedOut = await presence.isLockedOut()
        guard ProposalReviewRules.answerable(record) else {
            challenges.removeValue(forKey: id)
            return UIProposalChallengeBundleDTO(
                challenge: nil, item: ProposalReviewRules.item(record, bound: false, lockedOut: false))
        }
        if let live = challenges[id], live.contentHash == record.contentHash {
            guard live.uiConnection == uiConnection else { throw .notReviewable }
            return bundle(live, record: record, lockedOut: lockedOut)
        }
        let challenge = Challenge(
            id: UUID(), proposal: id, contentHash: record.contentHash,
            declineSummary: LoosenProposalService.declinePrompt(for: record),
            approveSummary: LoosenProposalService.prompt(for: record),
            approvable: ProposalReviewRules.promptText(record) != nil,
            uiConnection: uiConnection, issuedWall: now,
            expiresWall: min(now.addingTimeInterval(ProposalReviewLimits.challengeLifetime), ProposalReviewRules.expiresAt(record)))
        challenges[id] = challenge
        return bundle(challenge, record: record, lockedOut: lockedOut)
    }

    /// Applies one answer. The challenge is spent before anything else
    /// runs, whatever the outcome: a replay finds nothing.
    func complete(
        _ completion: UIProposalCompletion,
        uiConnection: AuthenticatedOperatorUIConnectionID,
        context: AuthenticatedRequestContext
    ) async throws(ProposalReviewError) -> UIProposalStatusDTO {
        prune()
        guard let challenge = challenges[completion.id], challenge.id == completion.challengeID else {
            throw .unknownProposal
        }
        guard challenge.uiConnection == uiConnection else { throw .notReviewable }
        challenges.removeValue(forKey: completion.id)
        let id = completion.id
        switch completion.decision {
        case .reject:
            // No prompt, and nothing gets looser; still on the record.
            let reply = await proposals.decide(
                params(challenge, .reject), now: clock, declineNeedsOwner: false, limitsPrompts: false
            ) { _ in (false, ConfirmOwnerActionReply(outcome: .declined)) }
            if reply.outcome == .rejected {
                remember(challenge.contentHash)
                _ = await audit(challenge.declineSummary, false, "rejected", context)
            }
            return ProposalReviewRules.status(after: reply, id: id) ?? UIProposalStatusDTO(id: id, status: .unknown)
        case .approve:
            // A change too long to show whole in the prompt is never
            // approved here, whatever the UI reports.
            guard challenge.approvable else { throw .notReviewable }
            if await presence.isLockedOut() {
                _ = await audit(
                    challenge.approveSummary, false, ConfirmOwnerActionReply.Outcome.lockedOut.rawValue, context)
                return UIProposalStatusDTO(id: id, status: .lockedOut)
            }
            guard let outcome = completion.outcome, outcome == .authenticated else {
                // The strike counts first, as on the terminal path: a log
                // that cannot be written must not stop declines counting.
                let reported = completion.outcome ?? .failed
                let locked = UnlockReviewRules.isStrike(reported) ? await presence.recordDecline() : false
                guard await audit(challenge.approveSummary, false, reported.rawValue, context) else {
                    throw .notRecorded
                }
                return UIProposalStatusDTO(id: id, status: locked ? .lockedOut : .declined)
            }
            let audit = self.audit
            // The CLI's approve path: re-read against the bound hash, the
            // same audit row before anything changes, then the same apply.
            let reply = await proposals.decide(params(challenge, .approve), now: clock, limitsPrompts: false) { prompt in
                let approved = ConfirmOwnerActionReply.Outcome.approved.rawValue
                guard await audit(prompt, true, approved, context) else {
                    return (false, ConfirmOwnerActionReply(outcome: .auditUnwritable))
                }
                return (true, ConfirmOwnerActionReply(outcome: .approved, presence: .menuBar))
            }
            if reply.outcome == .approved {
                remember(challenge.contentHash)
                await presence.recordApproval()
            }
            guard let status = ProposalReviewRules.status(after: reply, id: id) else { throw .notRecorded }
            return status
        }
    }

    /// Closes the caller's own review without answering it: the proposal
    /// stays waiting for the terminal or a later review.
    func release(
        id: ProposalID, uiConnection: AuthenticatedOperatorUIConnectionID
    ) async throws(ProposalReviewError) -> UIProposalStatusDTO {
        prune()
        guard let challenge = challenges[id] else { throw .unknownProposal }
        guard challenge.uiConnection == uiConnection else { throw .notReviewable }
        challenges.removeValue(forKey: id)
        let now = clock()
        let record = observe(await proposals.records(now: now) ?? []).last(where: { $0.id == id })
        return UIProposalStatusDTO(
            id: id, status: record.map { ProposalReviewRules.status($0, bound: false, lockedOut: false) } ?? .unknown)
    }

    /// A dead connection's reviews die with it; the proposals stay.
    func uiConnectionLost(_ uiConnection: AuthenticatedOperatorUIConnectionID) {
        challenges = challenges.filter { $0.value.uiConnection != uiConnection }
    }

    private func params(_ challenge: Challenge, _ decision: DecideProposalParams.Decision) -> DecideProposalParams {
        DecideProposalParams(
            id: challenge.proposal, contentHash: challenge.contentHash, decision: decision,
            clientSemver: ProtocolVersion.serviceSemver)
    }

    /// Notes the hashes of answered and expired rows; returns `records`.
    private func observe(_ records: [LoosenProposal]) -> [LoosenProposal] {
        for record in records where record.status != .pending { remember(record.contentHash) }
        return records
    }

    private func remember(_ hash: String) {
        if answeredHashes.count >= Self.answeredHashesCap { answeredHashes.removeAll() }
        answeredHashes.insert(hash)
    }

    private func prune() {
        let now = clock()
        challenges = challenges.filter { $0.value.expiresWall > now }
    }

    private func bundle(_ challenge: Challenge, record: LoosenProposal, lockedOut: Bool) -> UIProposalChallengeBundleDTO {
        UIProposalChallengeBundleDTO(
            challenge: UIProposalChallengeDTO(
                challengeID: challenge.id, id: challenge.proposal,
                uiConnectionID: challenge.uiConnection.rawValue, issuedWall: challenge.issuedWall,
                advisoryLifetimeSeconds: max(0, challenge.expiresWall.timeIntervalSince(challenge.issuedWall))),
            item: ProposalReviewRules.item(
                record, bound: true, lockedOut: lockedOut,
                answeredBefore: answeredHashes.contains(record.contentHash)))
    }
}

/// The proposal request vocabulary over one admitted operator-UI peer, with
/// the unlock bridge's gate: a handshake, not a discovery connection, the
/// pinned `operatorUI` role on this message, rvd's own euid, and a
/// registered operator-UI session. Platform-neutral so the gate and the
/// dispatch are tested on Linux.
enum ProposalReviewBridge {
    static func reply(
        _ request: UIProposalBridgeRequest,
        context: AuthenticatedRequestContext,
        handshakeOK: Bool,
        discoveryOnly: Bool,
        sessions: LiveOperatorUISessionRegistry,
        ceremony: ProposalReviewCeremonyService,
        ownerUserID: UInt32 = ServiceMethodAuthorization.ownerUserID
    ) async -> IPCResult {
        guard handshakeOK, !discoveryOnly, UnlockReviewRules.admits(context, ownerUserID: ownerUserID),
            let peer = context.peer,
            let session = await sessions.session(connectionID: peer.connectionID)
        else { return .error(.authorizationDenied) }
        do {
            switch request {
            case .proposalList:
                return .uiProposalList(await ceremony.list())
            case .proposalBind(let id):
                return .uiProposalChallengeBundle(try await ceremony.bind(id: id, uiConnection: session.uiConnection))
            case .proposalComplete(let completion):
                return .uiProposalStatus(
                    try await ceremony.complete(completion, uiConnection: session.uiConnection, context: context))
            case .proposalRelease(let id):
                return .uiProposalStatus(try await ceremony.release(id: id, uiConnection: session.uiConnection))
            }
        } catch {
            // Opaque: a refusal says nothing about which check failed.
            return .error(.authorizationDenied)
        }
    }
}
