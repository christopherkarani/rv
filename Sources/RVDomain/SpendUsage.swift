/// One model call's usage, as an agent reported it (its session log in the
/// box, or a key rv holds). rv never sits in the agent's sign-in traffic:
/// it reads what the agent already wrote down.
public struct SpendSample: Sendable, Hashable {
    /// The agent's word (`claude`, `codex`, `pi`, `opencode`, `agy`).
    public var agent: String
    /// The project folder the box runs on, or nil when unknown.
    public var project: String?
    /// The agent's session log (or key) the sample came from: samples
    /// with the same source and `callID` are the same call.
    public var source: String
    /// The provider's id for this call (Claude's message id), or nil.
    public var callID: String?
    /// Seconds since 1970.
    public var at: Double
    public var model: String?
    public var tokens: SpendTokens
    /// What the agent itself said the call cost (Pi does), or nil.
    public var reportedCost: SpendMoney?
    /// How the money was paid.
    public var payer: SpendPayer

    public init(
        agent: String, project: String?, source: String, callID: String?, at: Double, model: String?,
        tokens: SpendTokens, reportedCost: SpendMoney?, payer: SpendPayer
    ) {
        self.agent = agent
        self.project = project
        self.source = source
        self.callID = callID
        self.at = at
        self.model = model
        self.tokens = tokens
        self.reportedCost = reportedCost
        self.payer = payer
    }

    /// The call's cost: what the agent reported, else the price table's,
    /// else nil (rv counts the tokens but shows no dollars it can't back).
    public func cost(prices: SpendPriceTable = .current) -> SpendMoney? {
        if let reportedCost { return reportedCost }
        return model.flatMap { prices.price(for: $0) }.map { $0.cost(of: tokens) }
    }
}

/// Who paid for a call.
public enum SpendPayer: String, Sendable, Hashable, Codable {
    /// A Claude or ChatGPT plan sign-in: no per-token bill. The dollars are
    /// the same work at API prices, shown with `≈`.
    case plan
    /// An API key (one rv holds, or the agent's own): real money.
    case key
}

/// Token counts for one call. `input` excludes cache reads and writes.
public struct SpendTokens: Sendable, Hashable, Codable {
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64

    public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0) {
        self.input = max(0, input)
        self.output = max(0, output)
        self.cacheRead = max(0, cacheRead)
        self.cacheWrite = max(0, cacheWrite)
    }

    public static let zero = SpendTokens()

    public var total: Int64 { input &+ output &+ cacheRead &+ cacheWrite }

    public static func + (lhs: SpendTokens, rhs: SpendTokens) -> SpendTokens {
        SpendTokens(
            input: lhs.input &+ rhs.input, output: lhs.output &+ rhs.output,
            cacheRead: lhs.cacheRead &+ rhs.cacheRead, cacheWrite: lhs.cacheWrite &+ rhs.cacheWrite)
    }
}

/// `1.9M tokens`, `840K tokens`, `312 tokens`: what a person reads.
public func spendTokensDisplay(_ count: Int64) -> String {
    // From 999,500 the thousands would round to `1000K`.
    if count >= 999_500 {
        let tenths = (count + 50_000) / 100_000
        return "\(tenths / 10).\(tenths % 10)M tokens"
    }
    if count >= 1_000 { return "\((count + 500) / 1_000)K tokens" }
    return "\(count) tokens"
}
