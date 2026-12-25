import Foundation
@_spi(OwnerCheck) import RVHistory
import RVMCP

extension MCPEnvironment {
    /// The owner's yes to a change that rv's approvals key then signs, as
    /// one sheet. On macOS the key's own sheet is that proof (nothing is
    /// signed without it), so rv asks nothing first and the key's sheet
    /// says `sheet` ("RVApprovals is trying to <sheet>."). Elsewhere, and
    /// where the key asks nothing, the owner confirms `reason` first. Either
    /// way the next key use authenticates fresh, after the review.
    func ownerApprovesSigning(reason: String, sheet: String) async throws(SigningRefused) -> SigningApproval {
        #if canImport(LocalAuthentication)
        if approvalSigning.presenceAtSigning {
            approvalSigning.beginFreshAuthSaying(sheet)
            return SigningApproval(.atSigning)
        }
        #endif
        let outcome = await presence.confirm(reason, .deviceOwner(sheet: sheet))
        guard case .confirmed(let method) = outcome else {
            let why = if case .refused(let reason) = outcome { reason } else { "not confirmed" }
            let couldNotAsk = why == UserPresence.deviceOwnerRefusal || why == UserPresence.noTerminalRefusal
            throw SigningRefused(reason: why, declined: couldNotAsk == false)
        }
        // The integrity check may already have authenticated the key's
        // context; end that window so signing asks for itself.
        approvalSigning.beginFreshAuth()
        return SigningApproval(.confirmed(method: method))
    }
}

/// The owner's yes to a signed change, made only by
/// `MCPEnvironment.ownerApprovesSigning`: `owner` for the settings the change
/// also writes, and how they were asked.
struct SigningApproval: ~Copyable {
    let owner: OwnerApproval
    let asked: SigningAsk

    fileprivate init(_ asked: SigningAsk) {
        owner = OwnerApproval(checked: "owner (\(asked.method))")
        self.asked = asked
    }
}

/// The owner said no, or could not be asked.
struct SigningRefused: Error {
    let reason: String
    /// False when nobody could be asked.
    let declined: Bool
}

/// How the owner was asked about a signed change.
enum SigningAsk: Equatable, Sendable {
    /// Confirmed before signing.
    case confirmed(method: String)
    /// The approvals key's own sheet decides, when it signs: a failed
    /// signature is then a no (or a key rv could not use).
    case atSigning

    /// The audit's `authorized_by` for a signature that went through.
    var method: String {
        switch self {
        case .confirmed(let method): method
        case .atSigning: "Touch ID or password (rv's approvals key)"
        }
    }

    /// Whether a failed signature was the owner's no: they were asked by the
    /// key's own sheet, and the key is there to sign.
    func declined(_ error: MCPConfigurationError, signing: MCPApprovalSigning) -> Bool {
        self == .atSigning && error == .unreadable && signing.status() != .unavailable
    }

    /// What to say when signing failed after this approval.
    func signingFailure(_ text: String) -> String {
        guard case .atSigning = self else { return text }
        return "nothing signed: the Touch ID sheet was cancelled, or \(text)"
    }
}
