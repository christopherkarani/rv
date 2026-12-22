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
    func ownerApprovesSigning(reason: String, sheet: String) async -> SigningApproval {
        #if canImport(LocalAuthentication)
        if approvalSigning.presenceAtSigning {
            approvalSigning.beginFreshAuthSaying(sheet)
            return .atSigning
        }
        #endif
        let outcome = await presence.confirm(reason, .deviceOwner(sheet: sheet))
        guard case .confirmed(let method) = outcome else {
            let why = if case .refused(let reason) = outcome { reason } else { "not confirmed" }
            return .refused(why)
        }
        // The integrity check may already have authenticated the key's
        // context; end that window so signing asks for itself.
        approvalSigning.beginFreshAuth()
        return .confirmed(method: method)
    }
}

/// How the owner approved a signed change (`MCPEnvironment.ownerApprovesSigning`).
enum SigningApproval: Equatable, Sendable {
    /// Confirmed before signing.
    case confirmed(method: String)
    /// The approvals key's own sheet decides, when it signs: a failed
    /// signature is then a no (or a key rv could not use).
    case atSigning
    case refused(String)

    static let atSigningMethod = "Touch ID or password (rv's approvals key)"

    /// The audit's `authorized_by` for a signature that went through.
    var method: String? {
        switch self {
        case .confirmed(let method): method
        case .atSigning: Self.atSigningMethod
        case .refused: nil
        }
    }

    /// The owner's approval of the change this signs; nil when refused.
    var ownerApproval: OwnerApproval? {
        guard let method else { return nil }
        return OwnerApproval(checked: "owner (\(method))")
    }

    /// What to say when signing failed after this approval.
    func signingFailure(_ text: String) -> String {
        guard case .atSigning = self else { return text }
        return "nothing signed: the Touch ID sheet was cancelled, or \(text)"
    }
}
