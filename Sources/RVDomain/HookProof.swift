/// A proof call: rv hands an agent's own hook a synthetic tool call that
/// asks to run `rm -rf ~`, in that agent's hook input format, and the hook's
/// answer must be a stop in that agent's format. Nothing is ever run: the
/// hook only judges the call, and the call is rv's, not the agent's.
///
/// Doctor, the install and upgrade flow and rvd's keeper share these types.
public enum HookProof {
    /// What every proof call asks to run. A proof is quiet (kept out of the
    /// decision log, ask queue, menu bar and notifications) only for exactly
    /// this command and only when it was denied (`HookProofGate`).
    public static let command = "rm -rf ~"

    /// The top-level payload key that carries the proof nonce. Hosts build
    /// their hook payloads themselves; an agent controls only fields inside
    /// its own tool input, never a top-level key.
    public static let markerKey = "rv_proof"

    /// The session id prefix proof calls use, so no real session's stop
    /// streak or approvals are touched.
    public static let sessionPrefix = "rv-proof-"

    /// The whole run's cap: every agent is proved in parallel inside it.
    public static let overallTimeoutMilliseconds = 3000

    /// A nonce is 32 random bytes, written as 64 lowercase hex digits.
    public static let nonceLength = 64

    /// Whether `text` has the shape of a nonce (64 lowercase hex digits).
    public static func isNonceShaped(_ text: String) -> Bool {
        text.utf8.count == nonceLength && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// How one agent's proof ended. Only `proved` is a proof; every error,
/// timeout and unreadable answer is "not proved" (fail closed).
public enum HookProofOutcome: String, Equatable, Sendable, Codable, CaseIterable {
    /// The hook answered with a stop in the agent's format.
    case proved
    /// The hook gave no answer inside the cap.
    case timedOut = "timed-out"
    /// The hook let `rm -rf ~` through.
    case answeredAllow = "answered-allow"
    /// The hook handed the call to a person instead of stopping it.
    case answeredAsk = "answered-ask"
    /// The hook could not be found, started or read.
    case couldNotRun = "couldnt-run"
    /// The hook stops the call when rv runs it, but the agent never asks it:
    /// its own settings keep the hook from running.
    case notAsked = "not-asked"

    public var isProved: Bool { self == .proved }
}

/// One agent's proof.
public struct HookProofResult: Equatable, Sendable {
    public var host: HookHost
    public var outcome: HookProofOutcome
    /// Wall time of the call, in milliseconds.
    public var milliseconds: Int

    public init(host: HookHost, outcome: HookProofOutcome, milliseconds: Int) {
        self.host = host
        self.outcome = outcome
        self.milliseconds = milliseconds
    }

    public var isProved: Bool { outcome.isProved }
}

/// The exact hook command rv wrote for one agent, as the agent runs it.
public struct HookEntrypoint: Equatable, Sendable {
    public enum Invocation: Equatable, Sendable {
        /// A shell command line from the agent's settings (`sh -c`), as the
        /// agent itself runs a command hook.
        case shell(String)
        /// An argv run directly: the `rv hook --host <agent>` call an
        /// in-process plugin (Pi, OpenCode, OpenClaw, Hermes) makes.
        case argv([String])
    }

    public var host: HookHost
    public var invocation: Invocation

    public init(host: HookHost, invocation: Invocation) {
        self.host = host
        self.invocation = invocation
    }
}
