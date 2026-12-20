import Foundation
import RVDomain
import RVFileStore

/// The owner's budget (`budget.json` in rv's config dir): owner-only, like
/// the rest of rv's config, so an agent can't write it (rv's config dir is
/// a guarded path, and `rv budget` changes are owner-only).
public struct SpendBudgetFile: Sendable {
    public static let fileName = "budget.json"
    static let maximumBytes = 16 << 10

    public let url: URL

    public init(configDirectory: URL) {
        url = configDirectory.appendingPathComponent(Self.fileName)
    }

    /// The saved budget; `.none` when there is none. A file rv can't trust
    /// (a link, someone else's, unreadable, not a budget) reads as no
    /// budget and says why: counting never stops on a guess.
    public func load() -> (budget: SpendBudget, problem: String?) {
        switch OwnerOnlyFile.read(url, maximumBytes: Self.maximumBytes) {
        case .success(nil):
            return (.none, nil)
        case .success(let data?):
            do {
                return (try JSONDecoder().decode(SpendBudget.self, from: data), nil)
            } catch {
                return (.none, "budget.json isn't a budget rv can read")
            }
        case .failure(.unsafe(let why)):
            return (.none, "budget.json is not safe to read (\(why))")
        case .failure(.oversized), .failure(.unreadable):
            return (.none, "budget.json can't be read")
        }
    }

    /// Writes the budget, owner-only and atomically. False when it was not.
    public func save(_ budget: SpendBudget) -> Bool {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(budget) else { return false }
        return OwnerOnlyFile.write(data + Data("\n".utf8), to: url)
    }
}

/// The owner's local days: budgets reset at local midnight.
public struct SpendCalendar: Sendable {
    public var calendar: Calendar

    public init(calendar: Calendar = .current) {
        self.calendar = calendar
    }

    public func day(_ seconds: Double) -> SpendDay {
        let parts = calendar.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: seconds))
        return SpendDay(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
    }

    /// `count` days ending with the day of `now`, oldest first.
    public func days(endingAt now: Double, count: Int) -> [SpendDay] {
        let today = calendar.startOfDay(for: Date(timeIntervalSince1970: now))
        return (0..<max(0, count)).reversed().compactMap { back in
            calendar.date(byAdding: .day, value: -back, to: today).map { day($0.timeIntervalSince1970) }
        }
    }

    /// Seconds from `now` to the next local midnight.
    public func secondsToReset(from now: Double) -> Double {
        let date = Date(timeIntervalSince1970: now)
        guard let next = calendar.nextDate(after: date, matching: DateComponents(hour: 0, minute: 0), matchingPolicy: .nextTime)
        else { return 0 }
        return next.timeIntervalSince(date)
    }
}

/// Today's spend against the budget, as every screen and the stop read it.
public struct SpendToday: Sendable, Equatable {
    public var day: SpendDay
    public var total: SpendTotal
    public var budget: SpendBudget
    public var verdict: SpendBudgetVerdict
    /// Why the budget file was not used, or nil.
    public var budgetProblem: String?

    public init(day: SpendDay, total: SpendTotal, budget: SpendBudget, verdict: SpendBudgetVerdict, budgetProblem: String?) {
        self.day = day
        self.total = total
        self.budget = budget
        self.verdict = verdict
        self.budgetProblem = budgetProblem
    }

    /// Reads the mirrors and the budget file.
    public static func read(
        mirror: SpendMirror, budgetFile: SpendBudgetFile, calendar: SpendCalendar = SpendCalendar(),
        now: Double = Date().timeIntervalSince1970
    ) -> SpendToday {
        let ledger = SpendLedger(samples: mirror.samples())
        let day = calendar.day(now)
        let total = ledger.total(on: day, day: calendar.day)
        let (budget, problem) = budgetFile.load()
        return SpendToday(
            day: day, total: total, budget: budget, verdict: budget.verdict(spent: total.money, on: day), budgetProblem: problem)
    }
}
