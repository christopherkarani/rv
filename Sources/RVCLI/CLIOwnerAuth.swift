import Foundation
@_spi(OwnerCheck) import RVHistory
import RVIPC

#if canImport(LocalAuthentication)
import LocalAuthentication
#endif

/// Device-owner authentication failed or was unavailable.
enum AllowOnceAuthError: Error, Equatable {
    case required
    /// M5: the LA-prompt budget is exhausted (too many authentication
    /// prompts in the sliding window). Fail closed without prompting.
    case throttled
}

/// LA tripwire for `rv allow-once` mint/redeem. Step 8B P5c.
///
/// The TTY gate alone cannot stop a same-user coding agent with pty
/// access from redeeming a code it scraped from hook-deny output, so the
/// CLI requires one fresh device-owner authentication before minting or
/// redeeming. This never auto-prompts on agent ASK: it runs only inside an
/// explicit human `rv allow-once` invocation, after the TTY/robot/format
/// gates pass (typos and pipes never prompt).
///
/// Production (no `CLIProcess` context) always runs live
/// LocalAuthentication. A seamed test context authenticates only with an
/// explicit `.authenticated` override; any other outcome — or none —
/// fails closed, and tests never reach the live prompt.
enum CLIOwnerAuth {
    /// The device owner approved this action. `reason` names the action:
    /// the owner reads it in the prompt.
    ///
    /// macOS: runs LocalAuthentication. Linux: the owner's login password,
    /// verified by rvd (`OwnerConfirmation`), never just read and trusted
    /// here: a password this process merely reads proves nothing.
    /// Returns the owner's approval, which the change's store asks for.
    @discardableResult
    static func requireAuthenticated(reason: String) async throws -> OwnerApproval {
        if let context = CLIProcess.context {
            guard context.ownerAuthOutcome == .authenticated else {
                throw AllowOnceAuthError.required
            }
            return OwnerApproval(checked: OwnerConfirmation.testAuthorization)
        }
        #if canImport(LocalAuthentication)
        guard await liveOutcome(reason: reason) == .authenticated else {
            throw AllowOnceAuthError.required
        }
        return OwnerApproval(checked: "owner (Touch ID or password)")
        #else
        do {
            return try await OwnerConfirmation.check(reason)
        } catch {
            CommandContext.writeStderr(OwnerConfirmation.refusalText(error))
            throw AllowOnceAuthError.required
        }
        #endif
    }

    /// Before allow-once redeem asks rvd. macOS: no prompt here; rvd shows
    /// its own Touch ID or password prompt, so the owner sees exactly one.
    /// `notice` false: the caller already printed it (`rv unlock --always`
    /// prints it before its spinner starts).
    static func beginRedeem(code: String, notice: Bool = true) throws {
        try beginRvdPrompt(notice: notice ? redeemPromptNotice(code: code) : nil)
    }

    /// `rv allow-once mint`: the same gate as `beginRedeem`.
    static func beginMint() throws {
        try beginRvdPrompt(notice: mintPromptNotice)
    }

    private static func beginRvdPrompt(notice: String?) throws {
        if let context = CLIProcess.context {
            guard context.ownerAuthOutcome == .authenticated else {
                throw AllowOnceAuthError.required
            }
            return
        }
        #if canImport(LocalAuthentication)
        if let notice { CommandContext.writeStderr(notice + "\n") }
        #endif
    }

    static let mintPromptNotice =
        "Approve only the Touch ID or password prompt that names this exact command "
        + "(\"pre-arm a code to allow once …\"); decline any other."

    /// The agent holds the code too and can raise rvd's prompt itself, so
    /// the owner is told which prompt is theirs.
    static func redeemPromptNotice(code: String) -> String {
        "Approve only the Touch ID or password prompt for code \(code) "
            + "(it names the full command); decline any other."
    }

    /// Owner proof for allow-once redeem on Linux, asked for once rvd has
    /// answered with `reason`, its own description of the code it issued.
    /// Reads the login password from the terminal and returns it
    /// unverified; rvd verifies it before it plants anything, so callers
    /// must forward it, never act on it. macOS: none (rvd prompts itself).
    static func ownerProofForAttestation(reason: String) async throws -> OwnerProof? {
        if let context = CLIProcess.context {
            guard context.ownerAuthOutcome == .authenticated else {
                throw AllowOnceAuthError.required
            }
            return nil
        }
        #if canImport(LocalAuthentication)
        return nil
        #else
        if let locked = OwnerConfirmation.refusalIfAccountLocked() {
            FileHandle.standardError.write(Data(CLIErrorLine.text(locked).utf8))
            throw AllowOnceAuthError.required
        }
        guard let password = OwnerConfirmation.ownerPasswordForRvd(
            prompt: "\(reason)\nPassword for \(UserName.current ?? "your account"): ")
        else {
            throw AllowOnceAuthError.required
        }
        return OwnerProof(password: password)
        #endif
    }

    private static func liveOutcome(reason: String) async -> UIAuthenticationOutcome {
        #if canImport(LocalAuthentication)
        let context = LAContext()
        context.touchIDAuthenticationAllowableReuseDuration = 0
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .unavailable
        }
        do {
            try await context.evaluatePolicy(
                .deviceOwnerAuthentication, localizedReason: reason)
            return .authenticated
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .userFallback, .appCancel:
                return .cancelled
            case .systemCancel:
                return .invalidated
            case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet,
                .biometryLockout, .touchIDLockout, .notInteractive, .invalidContext:
                return .unavailable
            // Deprecated Touch ID aliases, Apple Watch/companion and accessory
            // biometry: no usable owner proof on this Mac.
            case .touchIDNotAvailable, .touchIDNotEnrolled, .watchNotAvailable,
                .biometryNotPaired, .biometryDisconnected:
                return .unavailable
            case .authenticationFailed, .invalidDimensions:
                return .failed
            @unknown default:
                // Fail closed: an unrecognized code is never treated as success.
                return .failed
            }
        } catch {
            return .failed
        }
        #else
        // No device-owner authentication on this platform: fail closed.
        // Piping a scraped code through redeem must not become authority.
        return .unavailable
        #endif
    }
}

extension CLIOwnerAuth {
    /// The live LocalAuthentication outcome, which needs no rvd. Used by
    /// `DaemonDownOwnerConfirmation` when rvd is down. `.unavailable` off macOS.
    static func localDeviceOwnerOutcome(reason: String) async -> UIAuthenticationOutcome {
        await liveOutcome(reason: reason)
    }
}
