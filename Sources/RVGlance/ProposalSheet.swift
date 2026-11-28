import Foundation
import RVDomain
import RVIPC

// F2 seam of K2 (Menu bar v5 / v5b, a loosen request in glass): what the
// sheet under the diamond shows for one loosen proposal, as a value.
// Display only: every field is rvd's projection of its own stored row, and
// nothing here can approve anything.

/// Who a proposal says it is from. The `from` label is the proposer's own
/// word, never verified: the sheet names an agent only when the label is
/// exactly one of rv's hosts, and never lets a label that reads as rv
/// speak. Anything else is "an agent", with the label quoted as its own.
public struct ProposalSpeaker: Sendable, Equatable {
    /// The host the label names exactly, if any.
    public var host: HookHost?
    /// The label as given, when it is not a host name; shown only quoted.
    public var selfDescribed: String?

    public init(from label: String?) {
        let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let readsAsRV = trimmed.lowercased().hasPrefix("rv")
        if !readsAsRV, let host = HookHost(rawValue: trimmed) {
            self.host = host
            selfDescribed = nil
        } else {
            host = nil
            selfDescribed = trimmed.isEmpty ? nil : trimmed
        }
    }

    /// "claude", or "an agent".
    public var name: String { host?.rawValue ?? "an agent" }

    /// "claude", or `an agent (calls itself "…")`.
    public var described: String {
        guard let selfDescribed else { return name }
        return "\(name) (calls itself \"\(selfDescribed)\")"
    }
}

/// One proposal waiting for the person, as the Glance state and the
/// notification etiquette see it: no change text, so nothing an agent
/// wrote reaches a banner or the lock screen.
public struct GlanceProposalAsk: Sendable, Equatable {
    public var id: ProposalID
    /// The agent that asked, when its self-chosen label names one. A
    /// proposal with none can still be answered on the sheet, but never
    /// notifies.
    public var host: HookHost?

    public init(id: ProposalID, host: HookHost?) {
        self.id = id
        self.host = host
    }

    /// The waiting proposals rvd listed, by id. Expired rows never ask.
    public static func asks(from items: [UIProposalSummaryDTO]) -> [ProposalID: GlanceProposalAsk] {
        var asks: [ProposalID: GlanceProposalAsk] = [:]
        for item in items where item.status == .waiting || item.status == .awaitingAuthentication {
            asks[item.id] = GlanceProposalAsk(id: item.id, host: ProposalSpeaker(from: item.from).host)
        }
        return asks
    }
}

/// The sheet for one proposal.
public struct ProposalSheet: Sendable, Equatable {
    public var id: ProposalID
    public var challengeID: UUID?
    /// "Needs you".
    public var title: String
    /// "claude is waiting · loosen · expires in 6d".
    public var subtitle: String
    /// "Looser: 2 packs are turned off: core.git, core.filesystem".
    public var looser: String
    /// Every pack that goes off, by exact id, one per row.
    public var packs: [String]
    /// "from claude · /Users/chris/rv".
    public var who: String
    /// "claude says", shown only beside `agentSays`.
    public var agentSaysLabel: String
    public var agentSays: String?
    /// "Check the words in your terminal: amber · otter · nine".
    public var checkWords: String
    /// "proposal p-3 · fingerprint 3f2a9c01b7d4 · rv proposals p-3".
    public var idLine: String
    /// What Allow does, said before the person answers.
    public var scope: String
    /// Set when nothing can be approved here; Allow stays off.
    public var unavailable: String?
    /// Set when rvd saw this exact content answered before.
    public var answeredBefore: String?

    public static let approveLabel = "Allow with Touch ID"
    public static let rejectLabel = "Deny"

    public var canApprove: Bool { unavailable == nil }
    /// Deny is offered only while rvd still holds a challenge.
    public var canReject: Bool { challengeID != nil }

    public init(_ item: UIProposalItemDTO, challengeID: UUID? = nil, now: Date) {
        let speaker = ProposalSpeaker(from: item.from)
        let agent = speaker.name
        let words = CheckWords.line(forFingerprint: item.fingerprint) ?? "unavailable"
        id = item.id
        self.challengeID = challengeID
        title = "Needs you"
        subtitle = "\(agent) is waiting · loosen · \(Self.expiry(item.expiresWall, now: now, status: item.status))"
        looser = "Looser: \(item.looser)"
        packs = item.packs
        who = (["from \(speaker.described)"] + (item.cwd.map { [$0] } ?? [])).joined(separator: " · ")
        agentSaysLabel = "\(agent) says"
        agentSays = item.agentSays
        checkWords = "Check the words in your terminal: \(words)"
        idLine = "proposal \(item.id) · fingerprint \(item.fingerprint) · rv proposals \(item.id)"
        scope = "Allow: rv makes this change now. Deny: nothing changes, and \(agent) is told no."
        unavailable = Self.unavailable(item, challengeID: challengeID)
        answeredBefore = item.answeredBefore
            ? "You already answered this one. It is waiting again with the same content." : nil
    }

    static func unavailable(_ item: UIProposalItemDTO, challengeID: UUID?) -> String? {
        switch item.status {
        case .expired: return "This proposal expired. Nothing changed."
        case .approved: return "This proposal was already approved."
        case .rejected, .alreadyDecided: return "This proposal was already answered."
        case .changed: return "This proposal changed after it was filed. Nothing changed."
        case .lockedOut: return UnlockSheet.lockedOutLine
        case .waiting, .awaitingAuthentication, .applyFailed, .declined, .unknown: break
        }
        if item.tooLongToApprove {
            return "This change is too long to approve here. Use rv proposals approve \(item.id) in a terminal."
        }
        guard challengeID != nil, item.approvable, CheckWords.line(forFingerprint: item.fingerprint) != nil else {
            return "This proposal can't be approved here. Use rv proposals approve \(item.id) in a terminal."
        }
        return nil
    }

    /// The Touch ID prompt's reason: rvd's own text for the stored row
    /// (the check words, what gets looser, the fingerprint), as sent. Never
    /// the agent's words. Nil when rvd gave none: nothing may be approved.
    public static func touchIDReason(_ item: UIProposalItemDTO) -> String? {
        item.promptText
    }

    static func expiry(_ at: Date, now: Date, status: UIProposalStatus) -> String {
        if status == .expired { return "expired" }
        let seconds = Int(at.timeIntervalSince(now))
        guard seconds >= 60 else { return "expires now" }
        if seconds < 3600 { return "expires in \(seconds / 60)m" }
        return seconds < 86_400 ? "expires in \(seconds / 3600)h" : "expires in \(seconds / 86_400)d"
    }
}

/// What the sheet says once an answer is in (the CLI's F2 words).
public enum ProposalOutcomeText {
    public static func line(_ status: UIProposalStatusDTO, looser: String) -> String {
        let done = CommandVocabulary.Glyph.done.rawValue
        let stopped = CommandVocabulary.Glyph.stopped.rawValue
        let id = status.id
        switch status.status {
        case .approved: return "\(done) Approved \(id): \(looser)"
        case .rejected: return "\(done) Declined \(id). Nothing changed."
        case .expired: return "\(stopped) \(id) expired. Nothing changed."
        case .alreadyDecided: return "\(done) \(id) was already answered."
        case .changed: return "\(stopped) \(id) changed after it was shown; nothing changed."
        case .applyFailed:
            let why = status.problem.map { ": \($0)." } ?? "."
            return "\(stopped) You approved \(id), but rv could not apply it\(why) Nothing changed; it is still waiting."
        case .declined: return "\(stopped) Nothing changed. Touch ID didn't pass."
        case .lockedOut: return "\(stopped) Nothing changed. \(UnlockSheet.lockedOutLine)"
        case .waiting, .awaitingAuthentication, .unknown: return "\(stopped) Nothing changed."
        }
    }
}

/// The proposal banner's actions, and where a tap leads. Like the unlock
/// banner's: an action never answers anything and never starts Touch ID.
/// It only opens the sheet.
public enum ProposalNoticeAction {
    public static let category = "rv.proposal"
    public static let review = "rv.proposal.review"
    public static let reviewTitle = "Review…"
    public static let idKey = "rv.proposal.id"

    public struct Route: Sendable, Equatable {
        public var id: ProposalID
    }

    /// Nil for a dismissal, an unknown action, or a banner that names no
    /// proposal.
    public static func route(actionID: String, id: String?) -> Route? {
        guard let id = id.flatMap(ProposalID.init(rawValue:)) else { return nil }
        switch actionID {
        case review, UnlockNoticeAction.openBanner: return Route(id: id)
        default: return nil
        }
    }
}
