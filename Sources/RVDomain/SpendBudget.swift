/// The owner's daily spend budget across all agents (`rv budget $20 a day`),
/// kept in rv's config dir. Only the owner changes it: an agent's `rv budget`
/// change is stopped by self-protection, and a raise asks for Touch ID.
public struct SpendBudget: Sendable, Equatable, Codable {
    /// The daily line, or nil when no budget is set (counting still runs).
    public var daily: SpendMoney?
    /// A one-day raise (`rv budget +$10 today`), for `day` only.
    public var raise: SpendRaise?
    /// Where rv tells you, in percent of the line.
    public var warnPercent: Int
    /// Set by the team in the console: `rv budget` shows it, the local
    /// change and raise are off.
    public var setByTeam: Bool

    public init(daily: SpendMoney? = nil, raise: SpendRaise? = nil, warnPercent: Int = 80, setByTeam: Bool = false) {
        self.daily = daily
        self.raise = raise
        self.warnPercent = warnPercent
        self.setByTeam = setByTeam
    }

    public static let none = SpendBudget()

    /// The line on `day`: the daily amount plus that day's raise.
    public func limit(on day: SpendDay) -> SpendMoney? {
        guard let daily else { return nil }
        guard let raise, raise.day == day else { return daily }
        return daily + raise.amount
    }

    /// Where `spent` stands against the line on `day`.
    public func verdict(spent: SpendMoney, on day: SpendDay) -> SpendBudgetVerdict {
        guard let limit = limit(on: day), limit.micros > 0 else { return .noBudget }
        if spent >= limit { return .spent(spent: spent, limit: limit) }
        let warnAt = SpendMoney(micros: limit.micros / 100 * Int64(min(100, max(1, warnPercent))))
        if spent >= warnAt { return .warned(spent: spent, limit: limit) }
        return .under(spent: spent, limit: limit)
    }

    private enum CodingKeys: String, CodingKey {
        case daily = "dailyMicros", raise, warnPercent, setByTeam
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        daily = try container.decodeIfPresent(Int64.self, forKey: .daily).map(SpendMoney.init(micros:))
        raise = try container.decodeIfPresent(SpendRaise.self, forKey: .raise)
        warnPercent = try container.decodeIfPresent(Int.self, forKey: .warnPercent) ?? 80
        setByTeam = try container.decodeIfPresent(Bool.self, forKey: .setByTeam) ?? false
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(daily?.micros, forKey: .daily)
        try container.encodeIfPresent(raise, forKey: .raise)
        try container.encode(warnPercent, forKey: .warnPercent)
        if setByTeam { try container.encode(true, forKey: .setByTeam) }
    }
}

/// A raise for one day.
public struct SpendRaise: Sendable, Equatable, Codable {
    public var day: SpendDay
    public var amount: SpendMoney

    public init(day: SpendDay, amount: SpendMoney) {
        self.day = day
        self.amount = amount
    }

    private enum CodingKeys: String, CodingKey { case day, amount = "amountMicros" }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        day = try container.decode(SpendDay.self, forKey: .day)
        amount = SpendMoney(micros: try container.decode(Int64.self, forKey: .amount))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(day, forKey: .day)
        try container.encode(amount.micros, forKey: .amount)
    }
}

/// A local calendar day, `2026-12-20`. Budgets reset at the owner's local
/// midnight; the caller turns a time into a day with its own calendar.
public struct SpendDay: Sendable, Hashable, Comparable, Codable {
    public var year: Int
    public var month: Int
    public var day: Int

    public init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    public static func < (lhs: SpendDay, rhs: SpendDay) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    /// `2026-12-20`.
    public var key: String {
        String(year) + "-" + (month < 10 ? "0" : "") + String(month) + "-" + (day < 10 ? "0" : "") + String(day)
    }

    public init?(key: String) {
        let parts = key.split(separator: "-")
        guard parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
            (1...12).contains(m), (1...31).contains(d)
        else { return nil }
        self.init(year: y, month: m, day: d)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let day = SpendDay(key: text) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "not a day: \(text)"))
        }
        self = day
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(key)
    }
}

/// Where today's spend stands against the line.
public enum SpendBudgetVerdict: Sendable, Equatable {
    /// No budget set: rv counts, never stops.
    case noBudget
    case under(spent: SpendMoney, limit: SpendMoney)
    /// Past `warnPercent`: rv tells you, nothing stops.
    case warned(spent: SpendMoney, limit: SpendMoney)
    /// At or past the line: new commands, edits and prompts stop.
    case spent(spent: SpendMoney, limit: SpendMoney)

    public var stops: Bool {
        switch self {
        case .spent: true
        case .noBudget, .under, .warned: false
        }
    }
}
