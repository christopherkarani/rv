/// An amount of US dollars, in millionths (micro-dollars), so sums of many
/// small model calls stay exact. Spend shown to a person always goes
/// through `display` (two decimals, thousands grouped): `$12.40`, `$1,284`.
public struct SpendMoney: Sendable, Hashable, Comparable, Codable {
    public var micros: Int64

    public init(micros: Int64) { self.micros = micros }

    public static let zero = SpendMoney(micros: 0)

    public static func dollars(_ whole: Int64, cents: Int64 = 0) -> SpendMoney {
        SpendMoney(micros: whole * 1_000_000 + cents * 10_000)
    }

    public static func < (lhs: SpendMoney, rhs: SpendMoney) -> Bool { lhs.micros < rhs.micros }
    public static func + (lhs: SpendMoney, rhs: SpendMoney) -> SpendMoney {
        let (sum, overflow) = lhs.micros.addingReportingOverflow(rhs.micros)
        return SpendMoney(micros: overflow ? Int64.max : sum)
    }
    public static func += (lhs: inout SpendMoney, rhs: SpendMoney) { lhs = lhs + rhs }
    public static func - (lhs: SpendMoney, rhs: SpendMoney) -> SpendMoney {
        SpendMoney(micros: lhs.micros &- rhs.micros)
    }

    /// `part` of this amount as a whole percent, rounded down; nil for a
    /// zero amount.
    public func percent(of total: SpendMoney) -> Int? {
        guard total.micros > 0 else { return nil }
        return Int((Double(micros) / Double(total.micros) * 100).rounded(.down))
    }

    /// `$12.40`, `$0.70`, `$1,284` (no cents from $1,000 up), `$0` for
    /// zero. Rounds to the nearest cent.
    public var display: String {
        let cents = (micros + (micros >= 0 ? 5_000 : -5_000)) / 10_000
        let negative = cents < 0
        let whole = abs(cents) / 100
        let fraction = abs(cents) % 100
        let grouped = groupThousands(whole)
        let body: String
        if whole >= 1_000 {
            body = grouped
        } else if cents == 0 {
            body = "0"
        } else {
            body = grouped + "." + (fraction < 10 ? "0" : "") + String(fraction)
        }
        return (negative ? "-$" : "$") + body
    }

    /// `$20` for whole dollars, else `display`: budget lines read "$20 a day".
    public var displayShort: String {
        micros % 1_000_000 == 0 && micros < 1_000_000_000 ? "$" + groupThousands(micros / 1_000_000) : display
    }

    /// Reads `$20`, `20`, `20.5`, `$1,000`, `$0.75`. Nil for anything else,
    /// a negative amount, more than two decimals, or over $1,000,000.
    public init?(parsing text: String) {
        var body = Substring(text)
        if body.first == "$" { body = body.dropFirst() }
        body = Substring(body.filter { $0 != "," })
        guard body.isEmpty == false, body.count <= 12 else { return nil }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let wholePart = parts.first, wholePart.isEmpty == false,
            wholePart.allSatisfy(\.isASCIIDigit), let whole = Int64(wholePart)
        else { return nil }
        var cents: Int64 = 0
        if parts.count == 2 {
            let fraction = parts[1]
            guard (1...2).contains(fraction.count), fraction.allSatisfy(\.isASCIIDigit), let value = Int64(fraction)
            else { return nil }
            cents = fraction.count == 1 ? value * 10 : value
        }
        guard whole <= 1_000_000 else { return nil }
        self = .dollars(whole, cents: cents)
    }
}

extension SpendMoney: CustomStringConvertible {
    /// Diagnostic only (`12400000µ$`); people read `display`.
    public var description: String { "\(micros)µ$" }
}

private func groupThousands(_ value: Int64) -> String {
    let digits = String(value)
    var out = ""
    for (index, character) in digits.enumerated() {
        if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
        out.append(character)
    }
    return out
}

extension Character {
    fileprivate var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
