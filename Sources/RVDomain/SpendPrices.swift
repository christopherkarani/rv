/// List prices per million tokens, for calls whose agent reports tokens but
/// no cost (Claude Code, Codex). A plan sign-in's dollars are this same work
/// at API prices (`SpendPayer.plan`, shown with `≈`). A model the table
/// doesn't know gets no dollars, never a guess.
///
/// Sources, checked 20 Dec 2026: Anthropic's pricing page
/// (docs.claude.com/en/docs/about-claude/pricing; 5-minute cache writes).
/// Bump `version` with every change so logs say which table priced a sum.
public struct SpendPriceTable: Sendable {
    public var version: String
    /// Longest prefix wins: `claude-opus-5-5` before `claude-opus-5`.
    public var models: [(prefix: String, price: SpendPrice)]

    public init(version: String, models: [(prefix: String, price: SpendPrice)]) {
        self.version = version
        self.models = models.sorted { $0.prefix.count > $1.prefix.count }
    }

    /// The price for a model id as an agent writes it: `claude-opus-5-5`,
    /// `claude-opus-5-5-20261101`, `anthropic/claude-opus-5.5`.
    public func price(for model: String) -> SpendPrice? {
        let key = spendModelKey(model)
        return models.first { key == $0.prefix || key.hasPrefix($0.prefix + "-") }?.price
    }

    public static let current = SpendPriceTable(version: "2026-12-20", models: [
        ("claude-fable-5-2", .perMillion(input: "8", cacheWrite: "10", cacheRead: "0.20", output: "40")),
        ("claude-fable-5-1", .perMillion(input: "10", cacheWrite: "12.50", cacheRead: "0.25", output: "50")),
        ("claude-fable-5", .perMillion(input: "10", cacheWrite: "12.50", cacheRead: "1", output: "50")),
        ("claude-opus-5-5", .perMillion(input: "4", cacheWrite: "5", cacheRead: "0.20", output: "20")),
        ("claude-opus-5", .perMillion(input: "5", cacheWrite: "6.25", cacheRead: "0.50", output: "25")),
        ("claude-opus-4-8", .perMillion(input: "5", cacheWrite: "6.25", cacheRead: "0.50", output: "25")),
        ("claude-opus-4-7", .perMillion(input: "5", cacheWrite: "6.25", cacheRead: "0.50", output: "25")),
        ("claude-opus-4-6", .perMillion(input: "5", cacheWrite: "6.25", cacheRead: "0.50", output: "25")),
        ("claude-opus-4-5", .perMillion(input: "5", cacheWrite: "6.25", cacheRead: "0.50", output: "25")),
        ("claude-sonnet-5-5", .perMillion(input: "2", cacheWrite: "2.50", cacheRead: "0.10", output: "10")),
        ("claude-sonnet-5", .perMillion(input: "2", cacheWrite: "2.50", cacheRead: "0.20", output: "10")),
        ("claude-sonnet-4-6", .perMillion(input: "3", cacheWrite: "3.75", cacheRead: "0.30", output: "15")),
        ("claude-sonnet-4-5", .perMillion(input: "3", cacheWrite: "3.75", cacheRead: "0.30", output: "15")),
        ("claude-haiku-5-5", .perMillion(input: "0.10", cacheWrite: "0.125", cacheRead: "0.01", output: "0.50")),
        ("claude-haiku-4-5", .perMillion(input: "1", cacheWrite: "1.25", cacheRead: "0.10", output: "5")),
    ])
}

/// Dollars per million tokens, held as micro-dollars per million tokens.
public struct SpendPrice: Sendable, Hashable {
    public var input: Int64
    public var cacheWrite: Int64
    public var cacheRead: Int64
    public var output: Int64

    public init(input: Int64, cacheWrite: Int64, cacheRead: Int64, output: Int64) {
        self.input = input
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
        self.output = output
    }

    /// From dollar strings as the pricing page writes them ("0.125").
    /// A string that isn't a price is a programming error in the table.
    static func perMillion(input: String, cacheWrite: String, cacheRead: String, output: String) -> SpendPrice {
        SpendPrice(
            input: priceMicros(input), cacheWrite: priceMicros(cacheWrite),
            cacheRead: priceMicros(cacheRead), output: priceMicros(output))
    }

    public func cost(of tokens: SpendTokens) -> SpendMoney {
        let sum = tokens.input.multipliedReportingOverflow(by: input).partialValue
            &+ tokens.output.multipliedReportingOverflow(by: output).partialValue
            &+ tokens.cacheRead.multipliedReportingOverflow(by: cacheRead).partialValue
            &+ tokens.cacheWrite.multipliedReportingOverflow(by: cacheWrite).partialValue
        return SpendMoney(micros: sum / 1_000_000)
    }
}

/// "0.125" dollars as micro-dollars (125_000). Up to six decimals.
private func priceMicros(_ text: String) -> Int64 {
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    let whole = Int64(parts[0]) ?? 0
    var fraction: Int64 = 0
    if parts.count == 2 {
        let digits = String(parts[1].prefix(6))
        fraction = (Int64(digits) ?? 0) * Int64(pow10(6 - digits.count))
    }
    return whole * 1_000_000 + fraction
}

private func pow10(_ exponent: Int) -> Int {
    (0..<max(0, exponent)).reduce(1) { value, _ in value * 10 }
}

/// `anthropic/claude-opus-5.5` → `claude-opus-5-5`; lower case, provider
/// prefix dropped, dots as dashes.
func spendModelKey(_ model: String) -> String {
    let lower = model.lowercased()
    let name = lower.split(separator: "/").last.map(String.init) ?? lower
    return String(name.map { $0 == "." ? "-" : $0 })
}
