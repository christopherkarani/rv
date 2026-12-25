/// Sums samples into what rv shows: today by agent and folder, the week by
/// day. The same sums feed bare `rv`, `rv usage`, `rv log week`, rv term
/// and the budget stop, so every screen agrees.
public struct SpendLedger: Sendable {
    public private(set) var samples: [SpendSample]
    public let prices: SpendPriceTable

    /// `samples` with repeats of one call (same source and call id) kept
    /// once: the last, which holds the call's final usage (Claude Code
    /// writes a reply once per content block).
    public init(samples: [SpendSample], prices: SpendPriceTable = .current) {
        var slot: [String: Int] = [:]
        var kept: [SpendSample] = []
        kept.reserveCapacity(samples.count)
        for sample in samples {
            if let call = sample.callID {
                let key = sample.source + "\u{1F}" + call
                if let index = slot[key] {
                    kept[index] = sample
                    continue
                }
                slot[key] = kept.count
            }
            kept.append(sample)
        }
        self.samples = kept
        self.prices = prices
    }

    /// One day's total and its rows, `day(of:)` mapping a sample's time to
    /// the owner's local day.
    public func total(on day: SpendDay, day dayOf: (Double) -> SpendDay) -> SpendTotal {
        var total = SpendTotal()
        for sample in samples where dayOf(sample.at) == day { total.add(sample, prices: prices) }
        return total
    }

    /// Each of `days`, in the order given.
    public func totals(on days: [SpendDay], day dayOf: (Double) -> SpendDay) -> [SpendTotal] {
        var byDay: [SpendDay: SpendTotal] = [:]
        let wanted = Set(days)
        for sample in samples {
            let day = dayOf(sample.at)
            guard wanted.contains(day) else { continue }
            byDay[day, default: SpendTotal()].add(sample, prices: prices)
        }
        return days.map { byDay[$0] ?? SpendTotal() }
    }
}

/// A sum of samples.
public struct SpendTotal: Sendable, Equatable {
    /// Dollars on plan sign-ins (shown `≈`).
    public var plan: SpendMoney = .zero
    /// Dollars on keys: real money.
    public var key: SpendMoney = .zero
    public var tokens: Int64 = 0
    /// Calls with tokens but no price rv can back: counted, not in dollars.
    public var unpricedCalls: Int = 0
    /// One row per agent and folder, most dollars first, then by name.
    public var rows: [SpendRow] {
        rowIndex.values.sorted {
            ($0.money, $1.agent, $1.project ?? "") > ($1.money, $0.agent, $0.project ?? "")
        }
    }
    private var rowIndex: [String: SpendRow] = [:]

    public init() {}

    public var money: SpendMoney { plan + key }
    /// Every dollar is on a plan: the total reads `≈`.
    public var isEstimate: Bool { plan.micros > 0 && key.micros == 0 }

    mutating func add(_ sample: SpendSample, prices: SpendPriceTable) {
        tokens &+= sample.tokens.total
        let cost = sample.cost(prices: prices)
        switch (cost, sample.payer) {
        case (nil, _): unpricedCalls += 1
        case (let cost?, .plan): plan += cost
        case (let cost?, .key): key += cost
        }
        let id = sample.agent + "\u{1F}" + (sample.project ?? "")
        var row = rowIndex[id] ?? SpendRow(agent: sample.agent, project: sample.project)
        row.tokens &+= sample.tokens.total
        if let cost { row.money += cost }
        if sample.payer == .key { row.keyMoney = true } else { row.planMoney = true }
        row.sources.insert(sample.source)
        rowIndex[id] = row
    }

    public static func == (lhs: SpendTotal, rhs: SpendTotal) -> Bool {
        lhs.plan == rhs.plan && lhs.key == rhs.key && lhs.tokens == rhs.tokens
            && lhs.unpricedCalls == rhs.unpricedCalls && lhs.rowIndex == rhs.rowIndex
    }
}

/// One agent in one folder.
public struct SpendRow: Sendable, Equatable {
    public var agent: String
    public var project: String?
    public var money: SpendMoney = .zero
    public var tokens: Int64 = 0
    /// Some dollars were plan work (`≈`).
    public var planMoney = false
    /// Some dollars were key money.
    public var keyMoney = false
    /// Session logs or keys: one per agent session.
    public var sources: Set<String> = []

    public init(agent: String, project: String?) {
        self.agent = agent
        self.project = project
    }

    /// `≈ $7.10` for plan work, `$1.50` for key money.
    public var moneyDisplay: String { (planMoney && keyMoney == false ? "≈ " : "") + money.display }
}
