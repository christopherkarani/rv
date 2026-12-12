import Foundation
import RVDomain

/// Allow-once redeem: asks rvd to plant one memory grant for a pending
/// code. The caller is an authenticated same-user peer and gets no
/// authority from its role: rvd plants only after the device owner
/// approves, on macOS in rvd's own LocalAuthentication prompt naming the
/// code rvd issued, on Linux with the login password in `ownerProof`
/// (asked for after a first request without one returns rvd's
/// description; see `ServiceRuntime.attestTTYRedemption`). rvd re-validates every field
/// and enforces per-epoch code single-use, so a buggy caller cannot plant
/// garbage or doubles.
///
/// The CLI sends the action DIGEST, never the view: pending rows store
/// fingerprints (views would leak secret-bearing commands into a
/// same-user-readable file). Spend matches the same digest.
public struct AttestTTYRedemptionParams: Sendable, Equatable, Codable {
    /// Grant fingerprint (`commandFingerprint` row field, B1-folded) of
    /// the reviewed pending row. Decode rejects non-64-hex bytes.
    public var fingerprint: GrantFingerprint
    public var cwd: WorkingDirectory
    /// sha256 hex of the redeemed unlock code. Dedupe key only; the code
    /// itself never crosses IPC.
    public var codeHash: CodeHash
    public var clientSemver: String
    /// M-07 content digest of the reviewed row's masked payload, when the
    /// row carried one. A digest only — exact segments never cross IPC.
    /// Nil (legacy rows and old clients) plants unbound, which fails
    /// closed on masked spends. Optional for wire compatibility: older
    /// clients omit the key and decode to nil. Decode rejects
    /// non-64-hex bytes.
    public var payloadDigest: ContentPayloadDigest?
    /// Linux: the owner's login password, which rvd verifies before
    /// planting. macOS sends none (rvd prompts itself). Optional for wire
    /// compatibility.
    public var ownerProof: OwnerProof?
    /// `rv unlock CODE --always`: after the owner check, rvd also saves an
    /// exception for this exact command in the repository the stop came
    /// from, then plants the once grant. rvd refuses (`alwaysRefused`) a
    /// stop `AlwaysAllowRefusal` refuses, before any prompt. Optional for
    /// wire compatibility; an older rvd ignores it and plants once only,
    /// which the CLI reports (no `alwaysRepo` in the reply).
    public var always: Bool?

    public init(
        fingerprint: GrantFingerprint,
        cwd: WorkingDirectory,
        codeHash: CodeHash,
        clientSemver: String,
        payloadDigest: ContentPayloadDigest? = nil,
        ownerProof: OwnerProof? = nil,
        always: Bool? = nil
    ) {
        self.fingerprint = fingerprint
        self.cwd = cwd
        self.codeHash = codeHash
        self.clientSemver = clientSemver
        self.payloadDigest = payloadDigest
        self.ownerProof = ownerProof
        self.always = always
    }
}

public struct AttestTTYRedemptionReply: Sendable, Equatable, Codable {
    /// False when this ceremony already planted this epoch (no second
    /// grant), or when `ownerCheck` says the owner did not approve.
    public var planted: Bool
    /// Issuing table epoch (audit correlation).
    public var epoch: String
    /// Set only when the owner check refused (declined or failed prompt,
    /// wrong password, lockout, a prompt already open, no prompt
    /// possible) or, on Linux, still needs the password
    /// (`proofRequired`); nothing was planted. Nil on a plant or an
    /// already-planted retry.
    public var ownerCheck: ConfirmOwnerActionReply?
    /// True with an `unavailable` owner check when rvd refused to prompt
    /// because it cannot show the whole command and cwd (too long once
    /// escaped). rvd never shows a shortened command for approval.
    public var notShowable: Bool?
    /// Linux: rvd's own description of the code it issued (exact command,
    /// cwd, rule; already escaped), set with a `proofRequired` owner check
    /// when the request carried no password. The CLI shows it above the
    /// password prompt and asks again with the password, so the owner reads
    /// what rvd will grant, not the same-user pending file.
    public var promptText: String?
    /// Set with `planted: true`: how rvd checked the owner before planting.
    /// The CLI refuses a plant without the presence this platform's rvd uses.
    public var presence: ConfirmOwnerActionReply.Presence?
    /// `always`: why rvd saved no exception. Nothing was planted either.
    public var alwaysRefused: AlwaysAllowRefusal?
    /// `always`: the repository root the saved exception is scoped to.
    /// Set only with the exception written.
    public var alwaysRepo: String?
    /// `always`: how long writing the exception took, in seconds.
    public var alwaysSeconds: Double?
    /// `always`: the exact command the exception holds (its matching view,
    /// as `rv allowlist remove` takes it), for the owner who just approved
    /// it at their terminal. The CLI shows it redacted.
    public var alwaysCommand: String?

    public init(
        planted: Bool, epoch: String, ownerCheck: ConfirmOwnerActionReply? = nil, notShowable: Bool? = nil,
        promptText: String? = nil, presence: ConfirmOwnerActionReply.Presence? = nil,
        alwaysRefused: AlwaysAllowRefusal? = nil, alwaysRepo: String? = nil, alwaysSeconds: Double? = nil,
        alwaysCommand: String? = nil
    ) {
        self.planted = planted
        self.epoch = epoch
        self.ownerCheck = ownerCheck
        self.notShowable = notShowable
        self.promptText = promptText
        self.presence = presence
        self.alwaysRefused = alwaysRefused
        self.alwaysRepo = alwaysRepo
        self.alwaysSeconds = alwaysSeconds
        self.alwaysCommand = alwaysCommand
    }
}
