import Foundation
import RVIsolation
#if canImport(XPC)
import Darwin
import RVJudgePool
import Security
#endif

/// Who may make rvd show its own owner prompt (Touch ID on macOS): approve
/// or decline a loosen proposal, or `confirmOwnerAction`. Only the genuine
/// rv CLI, so no other process picks the moment the owner's prompt appears
/// or writes the words in it.
///
/// - An installed peer-trust manifest always wins: only the pinned `.cli`
///   role.
/// - No manifest (the default one-click install): the peer's live code
///   must be rvd's own sibling `rv-cli` (or `rv`), the exact on-disk bytes
///   in rvd's install directory (same canonical path, same CDHash), signed
///   by the same team as rvd, with no injection entitlement. These facts
///   come from the peer's audit-token-bound code, never argv or env.
/// - A manifest that exists but fails validation, or any fact that cannot
///   be read: no sibling (and no peer holds a role then).
///
/// Where rvd checks a password instead (Linux), the password is the
/// authority and this gate is not used.
package struct OwnerPromptCallers: Sendable {
    package enum Trust: Sendable, Equatable {
        case manifest
        case siblingPin
        case invalid
    }

    /// Read on every call, so a manifest installed later wins at once.
    package var trust: @Sendable () -> Trust
    /// The peer's live code is rvd's sibling rv CLI (sibling pin only).
    package var isSiblingCLI: @Sendable (PeerCodeIdentity) -> Bool

    package init(
        trust: @escaping @Sendable () -> Trust,
        isSiblingCLI: @escaping @Sendable (PeerCodeIdentity) -> Bool
    ) {
        self.trust = trust
        self.isSiblingCLI = isSiblingCLI
    }

    package func allows(_ context: AuthenticatedRequestContext) -> Bool {
        guard let peer = context.peer else { return false }
        // Only a valid installed manifest grants `.cli` (peer capture), so
        // the role is enough wherever it appears.
        if context.componentRole == .cli { return true }
        switch trust() {
        case .siblingPin: return isSiblingCLI(peer.evidence.codeIdentity)
        case .manifest, .invalid: return false
        }
    }

    /// Nobody: for platforms without rvd's prompt, and the fail-closed case.
    package static let nobody = OwnerPromptCallers(trust: { .invalid }, isSiblingCLI: { _ in false })

    /// The sibling rule with the facts already read: `peer` is one of
    /// `siblings` (exact bytes, checked by `matches`), signed by rvd's
    /// team, with no injection entitlement, and hardened when rvd is.
    package static func isSibling(
        _ peer: PeerCodeIdentity, rvd: PeerCodeIdentity, siblings: [String],
        matches: (PeerCodeIdentity, String) -> Bool
    ) -> Bool {
        guard peer.injectionExceptions.isEmpty, peer.teamIdentifier == rvd.teamIdentifier,
              peer.isAdHoc == rvd.isAdHoc, rvd.hardenedRuntime == false || peer.hardenedRuntime
        else { return false }
        return siblings.contains { matches(peer, $0) }
    }

    /// The live gate for this rvd.
    package static func live() -> OwnerPromptCallers {
        #if canImport(XPC)
        guard let rvd = runningIdentity() else { return .nobody }
        let siblings = ["rv-cli", "rv"].compactMap { JudgePoolTrust.siblingPath($0) }
        guard siblings.isEmpty == false else { return .nobody }
        return OwnerPromptCallers(
            trust: {
                switch ProtectedPeerTrustConfiguration.hookTrustSource() {
                case .manifest: .manifest
                case .siblingPin: .siblingPin
                case .invalid: .invalid
                }
            },
            isSiblingCLI: { peer in
                isSibling(peer, rvd: rvd, siblings: siblings) { MacOSPeerCodeVerifier.matches(peer: $0, path: $1) }
            })
        #else
        return .nobody
        #endif
    }

    #if canImport(XPC)
    /// rvd's own signing identity, from its running code.
    private static func runningIdentity() -> PeerCodeIdentity? {
        var code: SecCode?
        // unsafe: `&` passes pointers to locals (`code`) that outlive the call.
        guard unsafe SecCodeCopySelf([], &code) == errSecSuccess, let code,
              let evidence = try? MacOSPeerCodeVerifier.capture(
                code: code, processID: getpid(), effectiveUserID: geteuid())
        else { return nil }
        return evidence.codeIdentity
    }
    #endif
}
