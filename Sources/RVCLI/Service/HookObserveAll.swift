import Foundation
import RVDomain
import RVHooks
import RVService

/// Swift twin of the C hook's `rv observe on` path (`rv.c`,
/// `observe_gate.h`): with `guard.observe` = `all` in the owner's config,
/// no hook call is stopped. A reply that stops or asks, and every way rvd
/// can fail to answer, becomes the host's allow, with a miss note. Reads
/// the config file the same way the observe fallback does
/// (`HookObserveFallback`): passwd home, regular file owned by this uid,
/// no organization policy directory.
enum HookObserveAll {
    /// Same sentences as the C constants (`kObserveAllUnchecked`, `kObserveAllRan`).
    static let uncheckedMessage =
        "rv is observing: rvd did not answer, so this ran unchecked. rv doctor shows why."
    static let ranMessage =
        "rv is observing: rv would have stopped this; it ran. rv log shows why."

    @Sendable static func live() -> Bool {
        #if DEBUG
        if OwnerHomeIsolation.onScratchHome() { return false }
        #endif
        return HookObserveFallback.ownerConfig().flatMap { GuardConfig(validatingJSON: $0) }?.observesAll ?? false
    }

    /// Twin of `rv_hook_reply_stops`.
    static func stops(_ wire: HookWire) -> Bool {
        if wire.exitCode != 0 { return true }
        return ["\"deny\"", "\"ask\"", "\"block\"", "\"continue\":false"].contains { wire.stdout.contains($0) }
    }

    /// The allow that replaces a stop rvd sent (`rvdAnswered`) or a
    /// failure to answer.
    static func allow(host: HookHost, rvdAnswered: Bool) -> HookWire {
        let allow = productionHostCodec(host).encodeAllow()
        return HookWire(
            stdout: allow.stdout, exitCode: allow.exitCode,
            stderr: (rvdAnswered ? ranMessage : uncheckedMessage) + "\n")
    }
}
