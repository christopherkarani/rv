import Foundation
import RVDomain
import RVIPC

// F2 seam of K2: the menu bar's review of an agent's loosen proposal, as a
// pure reducer beside `UnlockReview` and with its shape, but its own
// vocabulary and wire key: an unlock answers one exact stopped command, a
// proposal changes policy. The rules it keeps:
// - Touch ID starts only from an Allow tap on the sheet, which shows what
//   gets looser (every pack by id), and that tap names the challenge it
//   answers. Nothing else (a banner action, a list or bind reply) starts it;
// - the prompt's reason is rvd's own text for the stored proposal (what
//   gets looser and the check words), never the agent's;
// - a completion echoes exactly the challenge rvd bound, once: rvd spends
//   it on any answer. A declined prompt is reported, audited and counts
//   toward the owner-check lockout; the sheet binds again for a retry;
// - Deny is an answer here (unlike an unlock's): rvd records the proposal
//   as declined. It needs no Touch ID and loosens nothing;
// - an expired or decided proposal is shown as such and never approvable.

/// rvd's proposal-review calls. The macOS app adapts the operator-UI XPC
/// client; tests fake it.
public protocol ProposalBridge: Sendable {
    func list() async throws -> UIProposalListDTO
    func bind(id: ProposalID) async throws -> UIProposalChallengeBundleDTO
    func complete(_ completion: UIProposalCompletion) async throws -> UIProposalStatusDTO
    func release(id: ProposalID) async throws -> UIProposalStatusDTO
}

public struct ProposalReview: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case idle
        case binding(id: ProposalID)
        /// The sheet is up. `bundle.challenge` is nil when the proposal
        /// can no longer be answered: it is shown, nothing is offered.
        case reviewing(UIProposalChallengeBundleDTO)
        case authenticating(UIProposalChallengeBundleDTO)
        case completing(UIProposalChallengeBundleDTO, UIProposalDecision)
        case answered(id: ProposalID, UIProposalStatusDTO)
    }

    public enum Event: Sendable, Equatable {
        case refreshRequested
        case listReplied(Result<UIProposalListDTO, UnlockFailure>)
        /// Open the sheet for one proposal. Only opens it.
        case openTapped(id: ProposalID)
        case bindReplied(id: ProposalID, Result<UIProposalChallengeBundleDTO, UnlockFailure>)
        /// An Allow tap on the sheet showing `challenge`.
        case approveTapped(challenge: UUID)
        case authenticated(challenge: UUID, UIAuthenticationOutcome)
        /// A Deny tap on the sheet showing `challenge`.
        case rejectTapped(challenge: UUID)
        case completeReplied(challenge: UUID, Result<UIProposalStatusDTO, UnlockFailure>)
        case closeTapped
    }

    public enum Command: Sendable, Equatable {
        case list
        case bind(id: ProposalID)
        case authenticate(challenge: UUID, reason: String)
        case complete(UIProposalCompletion)
        case release(id: ProposalID)
    }

    public private(set) var items: [UIProposalSummaryDTO] = []
    public private(set) var omitted = 0
    public private(set) var phase: Phase = .idle
    public private(set) var notice: String?
    public private(set) var reachable = true
    /// Lists refused or missed in a row; the poll backs off on them.
    public private(set) var listFailures = 0
    /// What got looser (rvd's words) for the answer on show.
    public private(set) var answeredLooser: String?

    public init() {}

    /// The rows to show, oldest first.
    public var waiting: [UIProposalSummaryDTO] { items }

    public var onSheet: UIProposalChallengeBundleDTO? {
        switch phase {
        case .reviewing(let bundle), .authenticating(let bundle), .completing(let bundle, _): bundle
        case .idle, .binding, .answered: nil
        }
    }

    public var isBusy: Bool {
        switch phase {
        case .binding, .authenticating, .completing: true
        case .idle, .reviewing, .answered: false
        }
    }

    /// The unlock list's backoff: 4 s while rvd answers, doubling on each
    /// miss up to 5 minutes.
    public var pollDelay: Duration { UnlockReview.pollDelay(afterFailures: listFailures) }

    public mutating func reduce(_ event: Event) -> [Command] {
        switch event {
        case .refreshRequested:
            return [.list]

        case .listReplied(.success(let listed)):
            reachable = true
            listFailures = 0
            items = listed.items
            omitted = listed.omitted
            if case .reviewing(let bundle) = phase, bundle.challenge != nil, listed.omitted == 0,
                !listed.items.contains(where: { $0.id == bundle.item.id && $0.status == .waiting }) {
                phase = .idle
                notice = "That proposal was answered elsewhere or expired."
            }
            return []

        case .listReplied(.failure):
            reachable = false
            listFailures += 1
            return []

        case .openTapped(let id):
            guard !isBusy else { return [] }
            notice = nil
            phase = .binding(id: id)
            return [.bind(id: id)]

        case .bindReplied(let id, let result):
            guard case .binding(let pending) = phase, pending == id else { return [] }
            switch result {
            case .success(let bundle) where bundle.item.id == id && (bundle.challenge.map { $0.id == id } ?? true):
                // Only shows the sheet: Touch ID waits for a tap on it.
                phase = .reviewing(bundle)
                return []
            case .success:
                phase = .idle
                notice = UnlockFailure.refused.message
                return [.list]
            case .failure(let failure):
                phase = .idle
                notice = failure.message
                return [.list]
            }

        case .approveTapped(let tapped):
            guard case .reviewing(let bundle) = phase, let challenge = bundle.challenge,
                challenge.challengeID == tapped
            else { return [] }
            let sheet = ProposalSheet(bundle.item, challengeID: tapped, now: challenge.issuedWall)
            guard sheet.canApprove, let reason = ProposalSheet.touchIDReason(bundle.item) else {
                notice = sheet.unavailable
                return []
            }
            notice = nil
            phase = .authenticating(bundle)
            return [.authenticate(challenge: tapped, reason: reason)]

        case .authenticated(let tapped, let outcome):
            guard case .authenticating(let bundle) = phase, let challenge = bundle.challenge,
                challenge.challengeID == tapped
            else { return [] }
            // Every outcome goes to rvd: an authenticated one may apply,
            // any other only spends the challenge and is recorded.
            notice = UnlockReview.notAuthenticated(outcome).map(Self.proposalWords)
            phase = .completing(bundle, .approve)
            return [.complete(UIProposalCompletion(
                challengeID: tapped, id: challenge.id, decision: .approve, outcome: outcome))]

        case .rejectTapped(let tapped):
            guard case .reviewing(let bundle) = phase else { return [] }
            guard let challenge = bundle.challenge, challenge.challengeID == tapped else {
                // Nothing left to answer: just close.
                phase = .idle
                return []
            }
            notice = nil
            phase = .completing(bundle, .reject)
            return [.complete(UIProposalCompletion(
                challengeID: tapped, id: challenge.id, decision: .reject, outcome: nil))]

        case .completeReplied(let tapped, let result):
            guard case .completing(let bundle, _) = phase, let challenge = bundle.challenge,
                challenge.challengeID == tapped
            else { return [] }
            let id = challenge.id
            switch result {
            case .success(let status) where status.status == .declined || status.status == .lockedOut:
                // Nothing changed and the challenge is spent: bind again
                // so the sheet stays up for another try.
                if status.status == .lockedOut { notice = UnlockSheet.lockedOutLine }
                phase = .binding(id: id)
                return [.bind(id: id), .list]
            case .success(let status):
                answeredLooser = bundle.item.looser
                phase = .answered(id: id, status)
            case .failure(let failure):
                phase = .idle
                notice = failure.message
            }
            return [.list]

        case .closeTapped:
            switch phase {
            case .reviewing(let bundle):
                phase = .idle
                return bundle.challenge == nil ? [] : [.release(id: bundle.item.id)]
            case .answered, .idle:
                phase = .idle
                notice = nil
                return []
            case .binding, .authenticating, .completing:
                return []
            }
        }
    }

    /// The unlock sheet's Touch ID lines say "Nothing was allowed"; a
    /// proposal's say nothing changed.
    static func proposalWords(_ line: String) -> String {
        line.replacingOccurrences(of: "Nothing was allowed.", with: "Nothing changed.")
            .replacingOccurrences(of: "Use rv unlock in a terminal.", with: "Use rv proposals approve in a terminal.")
    }
}

/// Runs one reducer command against the ports and returns its reply event.
public enum ProposalReviewRunner {
    public static func run(
        _ command: ProposalReview.Command,
        bridge: any ProposalBridge,
        authenticator: any UnlockAuthenticator
    ) async -> ProposalReview.Event? {
        switch command {
        case .list:
            do {
                return .listReplied(.success(try await bridge.list()))
            } catch {
                return .listReplied(.failure(.unreachable))
            }
        case .bind(let id):
            do {
                return .bindReplied(id: id, .success(try await bridge.bind(id: id)))
            } catch {
                return .bindReplied(id: id, .failure(.refused))
            }
        case .authenticate(let challenge, let reason):
            return .authenticated(challenge: challenge, await authenticator.authenticate(reason: reason))
        case .complete(let completion):
            do {
                let reply = try await bridge.complete(completion)
                guard reply.id == completion.id else {
                    return .completeReplied(challenge: completion.challengeID, .failure(lost(completion)))
                }
                return .completeReplied(challenge: completion.challengeID, .success(reply))
            } catch let failure as UnlockFailure {
                // rvd answered, and the bridge says what it said.
                return .completeReplied(challenge: completion.challengeID, .failure(failure))
            } catch {
                return .completeReplied(challenge: completion.challengeID, .failure(lost(completion)))
            }
        case .release(let id):
            _ = try? await bridge.release(id: id)
            return nil
        }
    }

    /// No usable answer to `completion`. Only an authenticated approval can
    /// change anything.
    private static func lost(_ completion: UIProposalCompletion) -> UnlockFailure {
        completion.decision == .approve && completion.outcome == .authenticated
            ? .proposalUnknown : .unreachable
    }

    public static func send(
        _ event: ProposalReview.Event,
        to review: inout ProposalReview,
        bridge: any ProposalBridge,
        authenticator: any UnlockAuthenticator
    ) async {
        var queue = review.reduce(event)
        while !queue.isEmpty {
            let command = queue.removeFirst()
            if let reply = await run(command, bridge: bridge, authenticator: authenticator) {
                queue += review.reduce(reply)
            }
        }
    }
}
