import Foundation

// A box's asks: what the agent in a box may only send once its owner says
// so (a push to main, a request a secret's `approve` rule holds, a large
// upload to a new site). rvd holds each one for 15 minutes.
//
// Linux only. There the owner answers at a terminal (`rv box approve`), and
// the password in the request is the authority. On macOS rv's own approval
// window answers them over its own channel, and rvd refuses these methods.

/// One ask, as rvd shows it to the owner. Never a secret's value.
public struct BoxAsk: Codable, Sendable, Equatable {
    public struct Header: Codable, Sendable, Equatable {
        public var name: String
        public var value: String

        public init(name: String, value: String) {
            self.name = name
            self.value = value
        }
    }

    public var id: UUID
    /// The box's workspace session, as `rv box list` knows it.
    public var workspace: UUID
    /// Whether the box may keep sending to a site rv hasn't seen, rather
    /// than one request. `summary` is the whole question then.
    public var isUpload: Bool
    /// What it comes to, in rv's words (`push to main`); nil when the
    /// owner's own `approve` rule holds the request.
    public var summary: String?
    /// The name of the secret the request would spend.
    public var secret: String
    public var method: String
    public var host: String
    public var path: String
    public var bodyBytes: Int
    /// The headers that choose what the request does.
    public var headers: [Header]
    /// SHA-256 over the exact request. An answer sends it back unchanged.
    public var digest: String
    /// Milliseconds since 1970 (no `Date` crosses `rv.ipc.v1`).
    public var expiresAtMs: Int64

    public init(
        id: UUID, workspace: UUID, isUpload: Bool = false, summary: String?, secret: String, method: String, host: String, path: String,
        bodyBytes: Int, headers: [Header], digest: String, expiresAtMs: Int64
    ) {
        self.id = id
        self.workspace = workspace
        self.isUpload = isUpload
        self.summary = summary
        self.secret = secret
        self.method = method
        self.host = host
        self.path = path
        self.bodyBytes = bodyBytes
        self.headers = headers
        self.digest = digest
        self.expiresAtMs = expiresAtMs
    }
}

/// `listBoxAsks`: the asks that wait now.
public struct ListBoxAsksReply: Codable, Sendable, Equatable {
    public var asks: [BoxAsk]

    public init(asks: [BoxAsk]) {
        self.asks = asks
    }
}

/// `decideBoxAsk`: the owner's answer to the ask they were shown.
public struct DecideBoxAskParams: Codable, Sendable, Equatable {
    public enum Decision: String, Codable, Sendable, Equatable {
        case approve
        case decline
    }

    public var id: UUID
    public var digest: String
    public var decision: Decision
    /// The owner's login password, for rvd to check.
    public var proof: OwnerProof?
    public var clientSemver: String

    public init(id: UUID, digest: String, decision: Decision, proof: OwnerProof?, clientSemver: String) {
        self.id = id
        self.digest = digest
        self.decision = decision
        self.proof = proof
        self.clientSemver = clientSemver
    }
}

public struct DecideBoxAskReply: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable, Equatable {
        /// The box may send exactly that request, once, within a minute.
        case approved
        case declined
        /// The ask is not the one that was shown.
        case changed
        /// Answered before, out of time, or its box has ended.
        case notWaiting
        /// The owner check did not pass (`owner` says how).
        case ownerRefused
    }

    public var outcome: Outcome
    /// rvd's owner check answer, for `ownerRefused`.
    public var owner: ConfirmOwnerActionReply?

    public init(outcome: Outcome, owner: ConfirmOwnerActionReply? = nil) {
        self.outcome = outcome
        self.owner = owner
    }
}

public struct ListBoxAsksCall: IPCCall {
    public var method: IPCMethod { .listBoxAsks }

    public init() {}

    public static func extract(_ result: IPCResult) -> ListBoxAsksReply? {
        if case .listBoxAsks(let reply) = result { return reply }
        return nil
    }
}

public struct DecideBoxAskCall: IPCCall {
    public var params: DecideBoxAskParams
    public var method: IPCMethod { .decideBoxAsk(params) }

    public init(params: DecideBoxAskParams) {
        self.params = params
    }

    public static func extract(_ result: IPCResult) -> DecideBoxAskReply? {
        if case .decideBoxAsk(let reply) = result { return reply }
        return nil
    }
}
