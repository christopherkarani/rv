import Foundation
import RVDomain
import RVIPC

/// Where the owner answers what boxes ask for, on a system without rv's
/// approval window: the terminal shows the ask, rvd checks the password.
///
/// It decides through `ActionApprovalCeremonyService`, as the window does.
/// Each answer is a window of its own that is open just long enough to
/// give it: the ask is bound to it, and no other answer can use that.
struct BoxAskDesk: Sendable {
    let approvals: ActionApprovalCeremonyService

    func list() async -> ListBoxAsksReply {
        var asks: [BoxAsk] = []
        for item in await approvals.listActionReviews().items {
            if let ask = await ask(item) { asks.append(ask) }
        }
        asks.sort { ($0.expiresAtMs, $0.digest) < ($1.expiresAtMs, $1.digest) }
        return ListBoxAsksReply(asks: asks)
    }

    /// `confirm` runs rvd's owner check on rvd's own text for the ask and
    /// puts the outcome on record.
    func decide(
        _ params: DecideBoxAskParams,
        confirm: @Sendable (_ prompt: String) async -> (approved: Bool, reply: ConfirmOwnerActionReply)
    ) async -> DecideBoxAskReply {
        // What the owner is asked about is what rvd holds, compared with
        // what they were shown before anything is checked.
        guard let ask = await list().asks.first(where: { $0.id == params.id }) else {
            return DecideBoxAskReply(outcome: .notWaiting)
        }
        guard ask.digest == params.digest else { return DecideBoxAskReply(outcome: .changed) }
        // The password is the authority for a no as well: another program of
        // the same user must not answer for the owner.
        let owner = await confirm(Self.prompt(ask, params.decision))
        guard owner.approved else { return DecideBoxAskReply(outcome: .ownerRefused, owner: owner.reply) }
        let window = AuthenticatedOperatorUIConnectionID()
        do {
            let (challenge, _) = try await approvals.bindActionReview(approvalID: ask.id, uiConnection: window)
            guard challenge.actionDigestHex == params.digest else { return DecideBoxAskReply(outcome: .changed) }
            let status: HostActionApprovalStatus
            switch params.decision {
            case .approve:
                status = try await approvals.completeActionCeremony(
                    UIActionCompletion(
                        challengeID: challenge.challengeID, approvalID: ask.id, outcome: .authenticated),
                    uiConnection: window)
            case .decline:
                status = try await approvals.denyActionCeremony(
                    UIActionDeny(challengeID: challenge.challengeID, approvalID: ask.id), uiConnection: window)
            }
            switch status {
            // The box may have sent it already.
            case .authorized, .consumed: return DecideBoxAskReply(outcome: .approved)
            case .denied: return DecideBoxAskReply(outcome: .declined)
            case .pending, .awaitingAuthentication, .cancelled, .expired, .invalidated, .failed, .unknown:
                return DecideBoxAskReply(outcome: .notWaiting)
            }
        } catch {
            return DecideBoxAskReply(outcome: .notWaiting)
        }
    }

    /// Only a request on its way out of a box can wait on Linux: its host
    /// refuses every other kind before it gets here.
    private func ask(_ item: UIActionReviewItemDTO) async -> BoxAsk? {
        guard case .secretRequest(let request)? = await approvals.heldAction(item.approvalID),
            let expires = item.advisoryExpiresWall
        else { return nil }
        return BoxAsk(
            id: item.approvalID, workspace: item.workspaceSessionID, isUpload: request.isUploadQuestion,
            summary: request.edgeSummary, secret: request.secret, method: request.method, host: request.host, path: request.path,
            bodyBytes: request.bodyBytes,
            headers: request.operationHeaders.filter { $0.name != SecretRequestAction.edgeHeader }
                .map { BoxAsk.Header(name: $0.name, value: $0.value) },
            digest: item.actionDigestHex, expiresAtMs: Int64((expires.timeIntervalSince1970 * 1_000).rounded(.down)))
    }

    /// What the audit trail keeps with the owner's answer.
    static func prompt(_ ask: BoxAsk, _ decision: DecideBoxAskParams.Decision) -> String {
        let what = ask.summary ?? "\(ask.method) \(ask.host)\(ask.path) with \(ask.secret)"
        return DisplayedText.approvalField(
            "\(decision.rawValue) a box's ask: \(what.prefix(400)) [\(ask.digest.prefix(12))]")
    }
}
