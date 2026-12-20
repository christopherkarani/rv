import Foundation

/// What agents spent today, as rv term shows it (`rv budget`; mockup
/// https://claude.ai/artifact/Y5QAU7SWqyP4jXQeodhhnf, "rv term, near the
/// line"): a Spent row under Today, $ on each run, and the headline says
/// so once past 80%. Words come formatted; rv term adds tone and the bar.
public struct TermSpend: Equatable, Sendable {
    public enum Line: Equatable, Sendable {
        /// No budget: counted, nothing stops.
        case none
        case under
        /// Past 80%: told, nothing stops.
        case warned
        /// At or past the line: new commands, edits and prompts stop.
        case spent
    }

    /// `$16.20`, `≈ $16.20` on plan sign-ins.
    public var money: String
    /// `$20`, or nil with no budget.
    public var limit: String?
    public var percent: Int?
    public var line: Line
    /// `00:00`: when the line starts over.
    public var resets: String
    /// Each run's cost, by run id (`≈ $5.10`).
    public var runs: [String: String]

    public init(money: String, limit: String? = nil, percent: Int? = nil, line: Line = .none, resets: String = "00:00",
                runs: [String: String] = [:]) {
        self.money = money
        self.limit = limit
        self.percent = percent
        self.line = line
        self.resets = resets
        self.runs = runs
    }

    static let label = "Spent   "

    var tone: TermInk {
        switch line {
        case .spent: .stop
        case .warned: .watch
        case .none, .under: .fg
        }
    }

    /// `Spent   $16.20 of $20  ━━━━━━━━──  81% · resets 00:00`.
    func row(width: Int) -> [TermSpan] {
        var spans = [TermSpan(Self.label, .mute), TermSpan(money, tone)]
        guard let limit else {
            return spans + [TermSpan(" today", .mute)]
        }
        spans.append(TermSpan(" of \(limit)", .soft))
        let tail = "  \(percent ?? 0)% · resets \(resets)"
        let room = width - TermScreen.length(spans) - tail.count - 2
        let bar = min(40, room)
        if bar >= 8 {
            let filled = Int((Double(min(100, max(0, percent ?? 0))) / 100 * Double(bar)).rounded())
            spans += [TermSpan("  "), TermSpan(String(repeating: "━", count: filled), tone),
                      TermSpan(String(repeating: "─", count: bar - filled), .ghost)]
        }
        return spans + [TermSpan(tail, .mute)]
    }

    /// What the headline says instead of "Nothing needs you." past 80%.
    var calm: TermSpan? {
        switch line {
        case .warned: TermSpan("You've used \(percent ?? 80)% of today's budget.", .watch)
        case .spent: TermSpan("Today's budget is spent.", .stop)
        case .none, .under: nil
        }
    }

    /// `b` on Glance: where today stands and the command for more.
    func message(at now: Date) -> TermMessage {
        switch line {
        case .spent:
            TermMessage(text: "Today's budget is spent: \(money) of \(limit ?? "")", command: "rv budget +10 today", at: now)
        case .none:
            TermMessage(text: "\(money) spent today, no budget set", command: "rv budget 20 a day", at: now)
        case .under, .warned:
            TermMessage(text: "\(money) of \(limit ?? "") spent today", command: "rv budget", at: now)
        }
    }
}
