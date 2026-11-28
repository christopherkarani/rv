import Foundation
import RVDomain

// MARK: - Proposal-review wire (F2 seam of K2)
//
// The menu bar's answer to an agent's loosen proposal (`rv proposals`). Its
// own request key (`rv.ui-proposal-request`) and vocabulary beside the
// unlock review, on the same authenticated operator-UI session: an unlock
// answers one exact stopped command, a proposal changes policy, so the two
// never share a decision type.
//
// Same rules as the unlock wire: descriptive DTOs only; the UI echoes the
// bound challenge's exact ids; rvd re-validates every decisive call against
// the challenge it retained, the operator-UI peer, the bound connection,
// the stored proposal and its content hash. Approve needs a fresh
// device-owner authentication whose reason rvd built; reject needs none and
// changes nothing, and rvd records it.

/// Narrow UI service API for proposal reviews.
public enum UIProposalBridgeRequest: Sendable, Equatable {
    case proposalList
    case proposalBind(id: ProposalID)
    case proposalComplete(UIProposalCompletion)
    case proposalRelease(id: ProposalID)
}

extension UIProposalBridgeRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case proposalList, proposalBind, proposalComplete, proposalRelease
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .proposalList: try container.encode(EmptyPayload(), forKey: .proposalList)
        case .proposalBind(let id): try container.encode(id, forKey: .proposalBind)
        case .proposalComplete(let completion): try container.encode(completion, forKey: .proposalComplete)
        case .proposalRelease(let id): try container.encode(id, forKey: .proposalRelease)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        guard container.allKeys.count == 1 else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "one UIProposalBridgeRequest per frame"))
        }
        if container.contains(.proposalList) {
            self = .proposalList
        } else if let id = try container.decodeIfPresent(ProposalID.self, forKey: .proposalBind) {
            self = .proposalBind(id: id)
        } else if let completion = try container.decodeIfPresent(UIProposalCompletion.self, forKey: .proposalComplete) {
            self = .proposalComplete(completion)
        } else if let id = try container.decodeIfPresent(ProposalID.self, forKey: .proposalRelease) {
            self = .proposalRelease(id: id)
        } else {
            throw DecodingError.dataCorrupted(
                .init(codingPath: decoder.codingPath, debugDescription: "unknown UIProposalBridgeRequest"))
        }
    }
}

/// Approve (Touch ID) or reject (no prompt; nothing changes). Closed.
public enum UIProposalDecision: String, Sendable, Equatable, Codable, CaseIterable {
    case approve
    case reject
}

/// One answer. `outcome` is the fresh prompt's result for an approve, nil
/// for a reject.
public struct UIProposalCompletion: Sendable, Equatable, Codable {
    public let challengeID: UUID
    public let id: ProposalID
    public let decision: UIProposalDecision
    public let outcome: UIAuthenticationOutcome?

    public init(challengeID: UUID, id: ProposalID, decision: UIProposalDecision, outcome: UIAuthenticationOutcome?) {
        self.challengeID = challengeID
        self.id = id
        self.decision = decision
        self.outcome = outcome
    }
}

/// Where one proposal stands for the sheet. Unknown strings fail decode.
public enum UIProposalStatus: String, Sendable, Equatable, Codable, CaseIterable {
    case waiting
    case awaitingAuthentication
    /// Approved here and applied.
    case approved
    /// Declined here; nothing changed.
    case rejected
    /// Ran out of time before anyone answered; it can never be approved.
    case expired
    /// Already approved or declined elsewhere.
    case alreadyDecided
    /// Its stored content no longer matches what was shown; nothing changed.
    case changed
    /// Approved, but rvd could not apply it; it is still waiting.
    case applyFailed
    /// The owner's prompt did not pass: nothing changed, and it counts
    /// toward the owner-check lockout.
    case declined
    /// Too many declined owner checks lately.
    case lockedOut
    case unknown
}

/// One proposal as the list carries it: enough for a row, nothing more.
public struct UIProposalSummaryDTO: Sendable, Equatable, Codable {
    public let id: ProposalID
    /// Who asked, as the proposer called itself (`claude`), escaped and
    /// short. An untrusted label.
    public let from: String?
    /// rv's short words for the kind ("turn off 3 packs"), never agent text.
    public let title: String
    public let status: UIProposalStatus
    public let expiresWall: Date

    public init(id: ProposalID, from: String?, title: String, status: UIProposalStatus, expiresWall: Date) {
        self.id = id
        self.from = from
        self.title = title
        self.status = status
        self.expiresWall = expiresWall
    }
}

public struct UIProposalListDTO: Sendable, Equatable, Codable {
    public let items: [UIProposalSummaryDTO]
    public let omitted: Int

    public init(items: [UIProposalSummaryDTO], omitted: Int = 0) {
        self.items = items
        self.omitted = omitted
    }
}

/// One proposal projected for the sheet, from rvd's stored row only. Every
/// text field went through `DisplayedText.approvalField`.
public struct UIProposalItemDTO: Sendable, Equatable, Codable {
    public let id: ProposalID
    /// The first 12 hex digits of the content hash (`rv proposals <id>`).
    public let fingerprint: String
    public let from: String?
    public let cwd: String?
    /// rv's words for what gets looser (`PolicyLoosen.looser`), whole,
    /// never cut: the sheet scrolls it.
    public let looser: String
    /// Every pack that goes off, by exact id, as filed (a category or
    /// preset was expanded before it was filed). Empty for other kinds.
    public let packs: [String]
    /// The proposer's own words, when it gave a reason. Label them as its.
    public let agentSays: String?
    /// rvd's Touch ID reason for approving: what gets looser and the check
    /// words. Nil when this proposal cannot be approved here.
    public let promptText: String?
    /// The change is too long to show whole in a Touch ID prompt, so the
    /// menu bar never approves it (`rv proposals approve` does).
    public let tooLongToApprove: Bool
    /// rvd saw this exact content answered or expired before, and the row
    /// is waiting again.
    public let answeredBefore: Bool
    public let status: UIProposalStatus
    public let createdWall: Date
    public let expiresWall: Date

    public var approvable: Bool { promptText != nil }

    public init(
        id: ProposalID, fingerprint: String, from: String?, cwd: String?, looser: String, packs: [String],
        agentSays: String?, promptText: String?, status: UIProposalStatus, createdWall: Date, expiresWall: Date,
        tooLongToApprove: Bool = false, answeredBefore: Bool = false
    ) {
        self.id = id
        self.fingerprint = fingerprint
        self.from = from
        self.cwd = cwd
        self.looser = looser
        self.packs = packs
        self.agentSays = agentSays
        self.promptText = promptText
        self.tooLongToApprove = tooLongToApprove
        self.answeredBefore = answeredBefore
        self.status = status
        self.createdWall = createdWall
        self.expiresWall = expiresWall
    }
}

public struct UIProposalChallengeDTO: Sendable, Equatable, Codable {
    public let challengeID: UUID
    public let id: ProposalID
    public let uiConnectionID: UUID
    public let issuedWall: Date
    public let advisoryLifetimeSeconds: Double

    public init(challengeID: UUID, id: ProposalID, uiConnectionID: UUID, issuedWall: Date, advisoryLifetimeSeconds: Double) {
        self.challengeID = challengeID
        self.id = id
        self.uiConnectionID = uiConnectionID
        self.issuedWall = issuedWall
        self.advisoryLifetimeSeconds = advisoryLifetimeSeconds
    }
}

/// A bound review. `challenge` is nil when the proposal can no longer be
/// answered (expired or decided): the sheet shows it and offers nothing.
public struct UIProposalChallengeBundleDTO: Sendable, Equatable, Codable {
    public let challenge: UIProposalChallengeDTO?
    public let item: UIProposalItemDTO

    public init(challenge: UIProposalChallengeDTO?, item: UIProposalItemDTO) {
        self.challenge = challenge
        self.item = item
    }
}

public struct UIProposalStatusDTO: Sendable, Equatable, Codable {
    public let id: ProposalID
    public let status: UIProposalStatus
    /// Why an approved change could not be applied, escaped.
    public let problem: String?

    public init(id: ProposalID, status: UIProposalStatus, problem: String? = nil) {
        self.id = id
        self.status = status
        self.problem = problem
    }
}
