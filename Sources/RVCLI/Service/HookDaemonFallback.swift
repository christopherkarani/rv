#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHooks
import RVPolicy
import RVService
#if canImport(XPC)
import RVXPC
#endif

/// `RV_HOOK_WHEN_DOWN`: how a hook renders when rvd is down or hung
/// (`.unreachable` / `.timeout` / `.connection` / `.stopped`). Unset or any
/// value but `ask` and `deny` is `.allow`, the default (SPEC build 29): when
/// rvd is not running (`.unreachable`, `.stopped`) the call runs on the
/// host's allow wire and leaves a miss note, so rv can show how long it
/// wasn't checking; a running rvd that did not answer (`.timeout`,
/// `.connection`) stops. That is the loosest rendering, so no
/// value an agent writes into project-scoped host config loosens anything.
/// The owner may opt into stricter: exactly `ask` is `.ask` (the agent's
/// own prompt, for a daemon positively absent or known stopped, the two
/// the default runs; a slow or dropped rvd may be mid-decision, so those
/// stop), exactly `deny` is
/// `.deny` (observe never steps aside). Input, identity and protocol
/// failures always deny.
public enum HookWhenDown: String, Sendable, Equatable {
    case ask, deny, allow

    public static let environmentKey = "RV_HOOK_WHEN_DOWN"

    public init(environmentValue: String?) {
        switch environmentValue {
        case "ask": self = .ask
        case "deny": self = .deny
        default: self = .allow
        }
    }
}

/// Why the Swift hook path got no verdict from rvd. Mirrors the
/// daemon-unavailable classes of `Sources/rv-c/hook_fallback.h`.
///
/// `.unreachable` is the only class owner observe mode steps aside for, so
/// it means rvd was positively absent before any request byte was sent: a
/// Linux connect that failed with ENOENT/ECONNREFUSED on the uid-derived
/// socket, or a Darwin discovery connection launchd refused as invalid.
/// `.connection` is every other connection failure (dropped after send or
/// after the daemon was verified, an agent-chosen XDG_RUNTIME_DIR, an
/// unresolvable socket path, unrecognized errors): rvd drops in-flight
/// requests while draining, and an agent can trigger that.
///
/// `.stopped` is never classified from a transport error: it is
/// `.unreachable` under owner observe mode and `RV_HOOK_WHEN_DOWN=ask` when
/// the rvd state marker says rvd ran and was stopped or crashed without
/// announcing a restart (`RVDStateMarker`). It renders per the mode (the
/// host's native ask under `ask`), never the observe step-aside.
enum HookDaemonFailure: Sendable, Equatable, CaseIterable {
    case unreachable, timeout, untrusted, `protocol`, connection, stopped
}

/// Swift twin of `Sources/rv-c/hook_fallback.c` for daemon-unavailable
/// hooks. Allow and deny reuse each host codec's wire; Claude, Cursor, Pi
/// and OpenCode have a native ask, every other host falls back to its deny.
enum HookDaemonFallback {
    /// The stderr notice on the default allow when rvd is not running; the C
    /// client prints the same (`kDownAllowMessage`).
    static let downAllowMessage =
        "rv did not check this: rvd is not running, so it ran unchecked. rv doctor shows why."

    /// The stop's rule id (`rv.hook/<class>`); the C client prints the same.
    static func rule(for failure: HookDaemonFailure) -> String {
        switch failure {
        case .unreachable: "rv.hook/unreachable"
        case .timeout: "rv.hook/timeout"
        case .untrusted: "rv.hook/untrusted"
        case .protocol: "rv.hook/protocol"
        case .connection: "rv.hook/connection"
        case .stopped: "rv.hook/stopped"
        }
    }

    /// Why, in plain words: the card's headline; the C client prints the same.
    static func why(for failure: HookDaemonFailure) -> String {
        switch failure {
        case .unreachable: "rv wasn't running, so nothing ran"
        case .timeout: "rv was too slow to answer, so nothing ran"
        case .untrusted: "rv's background service failed its identity check"
        case .protocol: "rv's background service sent a reply rv can't read"
        case .connection: "rv lost its connection before it answered"
        case .stopped: "rv's background service stopped or crashed"
        }
    }

    /// Down or slow only, under the opt-in ask/deny: the stop is temporary,
    /// so the agent retries instead of giving up; rvd's supervisor restarts
    /// it. The C client prints the same (`kRetryAgain`).
    static func again(for failure: HookDaemonFailure) -> String? {
        switch failure {
        case .unreachable, .timeout: retryAgain
        case .untrusted, .protocol, .connection, .stopped: nil
        }
    }

    static let retryAgain = "rv is restarting itself. Run the same command again in about 5 seconds."

    /// The one rv command the owner runs; the C client prints the same.
    static func fix(for failure: HookDaemonFailure) -> String {
        switch failure {
        case .unreachable, .timeout, .connection:
            CommandVocabulary.Command.doctor.invocation
        case .untrusted, .protocol, .stopped:
            "\(CommandVocabulary.Command.service.invocation) restart"
        }
    }

    /// The stop for `failure`, in the card's shape: no command (the hook
    /// never read one), why, and the agent's step (retry once for a down or
    /// slow rvd, else the owner's fix). The rule id rides only in JSON.
    static func notice(for failure: HookDaemonFailure, owner: OwnerName) -> StopNotice {
        let fix = fix(for: failure)
        let who = again(for: failure).map { "\($0) If it stops again, ask \(owner.spoken) to run  \(fix)." }
            ?? ownerRunsLine(fix, owner: owner)
        return StopNotice(
            subject: nil, rule: rule(for: failure), why: why(for: failure), who: who,
            you: ownerRunsYouLine(fix))
    }

    /// The stop text for `failure`.
    static func message(for failure: HookDaemonFailure, owner: OwnerName) -> String {
        notice(for: failure, owner: owner).text
    }

    /// `ownerObserves`: the owner's config file puts `host` in observe mode
    /// (`HookObserveFallback`) and the client consulted it (only under
    /// `.ask`); an unreachable daemon then steps aside. A slow or dropped one
    /// does not: it may be live and would still have enforced rv's
    /// self-protection, and an agent can cause either. Under `.allow` (the
    /// default) `.unreachable` and `.stopped` run with `downAllowMessage`;
    /// `.timeout` and `.connection` stop.
    static func wire(
        host: HookHost,
        failure: HookDaemonFailure,
        mode: HookWhenDown,
        ownerObserves: Bool = false,
        owner: OwnerName
    ) -> HookWire {
        let message = message(for: failure, owner: owner)
        // A daemon that fails identity verification may be an impostor, and a
        // malformed reply carries no trustworthy verdict: never soften those.
        guard failure == .unreachable || failure == .timeout || failure == .connection || failure == .stopped else {
            return deny(host: host, message: message)
        }
        if ownerObserves, failure == .unreachable {
            return allow(host: host, notice: HookObserveFallback.message)
        }
        // The default runs the call only when rvd is proven absent or known
        // stopped. A running rvd that did not answer (a timeout, or a
        // connection failure that proves nothing) stops: a command rv takes
        // too long to read must not run because it was slow (padding
        // attack, review of build 29).
        if mode == .allow, failure == .unreachable || failure == .stopped {
            return allow(host: host, notice: downAllowMessage)
        }
        // `ask` prompts for an rvd that is not running (absent or known
        // stopped): the two the default lets run, so `ask` is never looser.
        guard mode == .ask, failure == .unreachable || failure == .stopped else {
            return deny(host: host, message: message)
        }
        return ask(host: host, message: message) ?? deny(host: host, message: message)
    }

    /// Whether this rendering is a stop or an unchecked run rvd caused, and
    /// so leaves a miss note (`HookMissNotes`): every class, unless observe
    /// steps aside or the host's native ask hands the call to the person.
    /// The default down allow is always noted. Twin of
    /// `rv_hook_fallback_notes_miss`.
    static func notesMiss(host: HookHost, failure: HookDaemonFailure, mode: HookWhenDown, ownerObserves: Bool) -> Bool {
        guard failure == .unreachable || failure == .stopped else { return true }
        if ownerObserves, failure == .unreachable { return false }
        return mode != .ask || (host != .claude && host != .cursor)
    }

    /// The stop's rule id without its `rv.hook/` prefix is the note's reason
    /// family; the note keeps the whole rule id, as the C hook does.
    static func missNote(host: HookHost, failure: HookDaemonFailure, at: Int64, waitedMs: Int64?) -> HookMissNote {
        HookMissNote(at: at, agent: host.rawValue, reason: rule(for: failure), waitedMs: waitedMs)
    }

    /// Classifies a transport-level error from the hook consult send. Same
    /// resolution as the C hook (`Sources/rv-c/rv.c`): only a typed
    /// positive-absence error is `.unreachable`.
    static func classify(_ error: any Error) -> HookDaemonFailure {
        if let error = error as? ServiceTransportError {
            switch error {
            case .timeout: return .timeout
            case .connectFailed: return .unreachable
            case .interrupted: return .connection
            case .decodeFailed, .unexpected: return .protocol
            }
        }
        if error is DecodingError {
            return .protocol
        }
#if canImport(XPC)
        if let error = error as? XPCEvaluateClientError {
            switch error {
            case .authenticationFailed: return .untrusted
            case .connectFailed: return .unreachable
            case .connectionLost, .cancelled: return .connection
            case .malformedReply: return .protocol
            }
        }
#endif
#if os(Linux)
        if let error = error as? UnixServiceConnection.TransportFailure {
            switch error {
            case .untrustedDaemon: return .untrusted
            case .frameTooLarge: return .protocol
            case .connect(let code):
                // A raw miss is not proof of absence: the transport maps a miss
                // on the uid-derived socket to `.connectFailed` itself.
                return [EAGAIN, EWOULDBLOCK, ETIMEDOUT, EINPROGRESS].contains(code) ? .timeout : .connection
            case .io(let code):
                return code == EAGAIN || code == EWOULDBLOCK ? .timeout : .connection
            case .noSocketPath: return .connection
            }
        }
#endif
        // Unrecognized failure: not proof rvd is absent, so never the observe
        // step-aside. Rendered per RV_HOOK_WHEN_DOWN (runs, noted, by default).
        return .connection
    }

    private static func allow(host: HookHost, notice: String) -> HookWire {
        let allow = productionHostCodec(host).encodeAllow()
        return HookWire(stdout: allow.stdout, exitCode: allow.exitCode, stderr: notice + "\n")
    }

    private static func deny(host: HookHost, message: String) -> HookWire {
        productionHostCodec(host).encodeDeny(reason: message, rule: nil)
    }

    private static func ask(host: HookHost, message: String) -> HookWire? {
        productionHostCodec(host).encodeNativeAsk(reason: message)
    }

}

/// Swift twin of `Sources/rv-c/observe_gate.c`: whether a hook that could
/// not reach rvd may step aside because the owner chose observe mode. Reads only `config.json` under the passwd home, never
/// `$HOME`, `RV_GUARD_MODE` or other environment. True only when no
/// organization policy directory exists, the config is a regular file (no
/// symlink) owned by this uid, not group- or world-writable, at most
/// `configMaxBytes`, and selects observe for `host`.
enum HookObserveFallback {
    static let configMaxBytes = ObserveAllSwitch.configMaxBytes

    /// Same sentence as the C constant (pinned by HookDaemonFallbackTests).
    static let message =
        "RV observe mode: daemon unavailable, so this call was allowed without being checked or logged. Run `rv doctor`."

    @Sendable static func live(host: HookHost) -> Bool {
        guard let data = ownerConfig() else { return false }
        return applies(data, host: host)
    }

    /// The owner's config.json bytes under the passwd home, when every
    /// file check holds; nil otherwise. Shared with `HookObserveAll`.
    static func ownerConfig() -> Data? {
        guard let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir else { return nil }
        let home = String(cString: dir)
        guard home.hasPrefix("/") else { return nil }
        return ownerConfig(
            configFile: home + "/.config/rv/config.json", managedDirectory: ManagedPolicyLocation.installedDirectory)
    }

    static func ownerConfig(configFile: String, managedDirectory: String) -> Data? {
        ObserveAllSwitch.ownerConfig(configFile: configFile, managedDirectory: managedDirectory)
    }

    static func applies(configFile: String, managedDirectory: String, host: HookHost) -> Bool {
        guard let data = ownerConfig(configFile: configFile, managedDirectory: managedDirectory) else { return false }
        return applies(data, host: host)
    }

    private static func applies(_ data: Data, host: HookHost) -> Bool {
        // A pause never steps the fallback aside: with rvd down there is no
        // ObserveFloor, so an agent could extend the pause or edit rv's
        // config unchecked. Agents' temporary blocks still apply (they only
        // tighten). rv.c ignores both and reads the stored mode.
        var config = GuardConfig(jsonData: data)
        config.pause = nil
        return GuardModeResolution.resolve(config, host: host, environment: [:], now: Date()) == .observe
    }

    /// Twin of rv.c's `rvd_state_allows_observe`: the rvd state marker under
    /// the passwd home lets observe step aside (rvd never ran here, or a
    /// restart was announced and is still due).
    @Sendable static func rvdStateAllowsObserve() -> Bool {
        guard let path = RVDStateMarker.passwdPath() else { return false }
        return RVDStateMarker.read(path: path, now: RVDStateMarker.now()).allowsObserve
    }
}
