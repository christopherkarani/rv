/// What rv does with one request leaving a box through a key it holds
/// (plan piece 4.1). Three verdicts, strictest wins.
public enum EdgeVerdict: Hashable, Sendable {
    /// Forward it and keep a line in the log.
    case pass(log: String)
    /// Hold it for the user's yes. The ask approves exactly what
    /// ``EdgeAsk/binding`` names, once.
    case ask(EdgeAsk)
    /// Refuse it. No ask can let it through.
    case stop(reason: String)

    /// Stop over ask over pass. Asks are merged into one that binds every
    /// part, so a yes covers exactly what was shown.
    public static func strictest(_ verdicts: [EdgeVerdict]) -> EdgeVerdict {
        if let stop = verdicts.first(where: \.isStop) { return stop }
        let asks = verdicts.compactMap(\.ask)
        if asks.isEmpty == false { return .ask(EdgeAsk.merged(asks)) }
        let logs = verdicts.compactMap { verdict -> String? in
            if case .pass(let log) = verdict { return log }
            return nil
        }
        return .pass(log: logs.joined(separator: "; "))
    }

    public var isStop: Bool {
        if case .stop = self { return true }
        return false
    }

    public var ask: EdgeAsk? {
        if case .ask(let ask) = self { return ask }
        return nil
    }

    /// One line for logs and the user: `pass: ...`, `ask: ...`, `stop: ...`.
    public var line: String {
        switch self {
        case .pass(let log): "pass: \(log)"
        case .ask(let ask): "ask: \(ask.summary)"
        case .stop(let reason): "stop: \(reason)"
        }
    }
}

/// One thing the user is asked to approve.
public struct EdgeAsk: Hashable, Sendable {
    /// What the user reads, in plain words: `push to main in o/r (abc123..def456)`.
    public var summary: String
    public var binding: EdgeApprovalBinding

    public init(summary: String, binding: EdgeApprovalBinding) {
        self.summary = summary
        self.binding = binding
    }

    static func merged(_ asks: [EdgeAsk]) -> EdgeAsk {
        guard asks.count > 1 else { return asks[0] }
        let summary = asks.map(\.summary).joined(separator: "; ")
        let tuples = asks.compactMap { ask -> [EdgeRefTuple]? in
            if case .refUpdates(let tuples) = ask.binding { return tuples }
            return nil
        }
        // Only when every part is a ref update can the yes bind tuples alone.
        if tuples.count == asks.count { return EdgeAsk(summary: summary, binding: .refUpdates(tuples.flatMap { $0 })) }
        return EdgeAsk(summary: summary, binding: .exactRequest)
    }
}

/// What a yes is bound to (plan piece 4.3).
public enum EdgeApprovalBinding: Hashable, Sendable {
    /// These ref updates and nothing else: repo, ref, old and new commit.
    /// A retried push builds a different pack (different body bytes) but
    /// the same tuples, so the yes still matches it, once.
    case refUpdates([EdgeRefTuple])
    /// The request exactly as sent: method, target, body and headers.
    /// API calls are deterministic, so a retry is byte-identical.
    case exactRequest

    /// The canonical text a digest is taken over, or nil for `exactRequest`
    /// (the gateway binds the request's own hashes). Sorted, so the order
    /// git happened to list refs in does not matter.
    public var canonical: String? {
        guard case .refUpdates(let tuples) = self else { return nil }
        return (["rv.edge.ref-updates.v1"] + tuples.map(\.canonical).sorted()).joined(separator: "\n")
    }
}

/// One ref update a yes approves.
public struct EdgeRefTuple: Hashable, Sendable {
    public var repository: String
    public var ref: String
    public var old: GitObjectName
    public var new: GitObjectName

    public init(repository: String, ref: String, old: GitObjectName, new: GitObjectName) {
        self.repository = repository
        self.ref = ref
        self.old = old
        self.new = new
    }

    var canonical: String { "\(repository.lowercased()) \(ref) \(old.hex) \(new.hex)" }
}
