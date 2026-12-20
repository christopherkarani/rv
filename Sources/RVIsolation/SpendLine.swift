import Foundation
import RVDomain
import RVPolicy
import Synchronization

/// Whether today's budget is spent, for the box's egress proxy
/// (`rv budget`, choice 4: at the line the gateway refuses model calls).
/// Box agents run no rv hook per command; their next model call is where
/// the line holds. Read at most every `refresh` seconds.
///
/// Never stops on a guess: no budget, a budget file rv can't trust, or
/// nothing counted means not spent.
public final class SpendLine: Sendable {
    private struct Cached: Sendable {
        var at: Double
        var spent: Bool
    }

    private let mirror: SpendMirror
    private let budgetFile: SpendBudgetFile
    private let calendar: SpendCalendar
    private let refresh: Double
    private let now: @Sendable () -> Double
    private let cache = Mutex<Cached?>(nil)
    /// One Mac notification per day at 80% and one at the line.
    private let notify: (@Sendable (String) -> Void)?

    public init(
        mirror: SpendMirror, budgetFile: SpendBudgetFile, calendar: SpendCalendar = SpendCalendar(), refresh: Double = 2,
        now: @escaping @Sendable () -> Double = { Date().timeIntervalSince1970 },
        notify: (@Sendable (String) -> Void)? = nil
    ) {
        self.mirror = mirror
        self.budgetFile = budgetFile
        self.calendar = calendar
        self.refresh = refresh
        self.now = now
        self.notify = notify
    }

    /// The owner's mirrors and budget, or nil without a home.
    public static func live(home: HomeDirectory? = HomeDirectory.process()) -> SpendLine? {
        guard let home else { return nil }
        return SpendLine(
            mirror: SpendMirror(home: home.path),
            budgetFile: SpendBudgetFile(configDirectory: RVPolicyPaths.configDirectory(home: home)),
            notify: SpendNotice.post)
    }

    public func isSpent() -> Bool {
        let time = now()
        if let cached = cache.withLock({ $0 }), time - cached.at < refresh { return cached.spent }
        let today = SpendToday.read(mirror: mirror, budgetFile: budgetFile, calendar: calendar, now: time)
        let spent = today.budgetProblem == nil && today.verdict.stops
        cache.withLock { $0 = Cached(at: time, spent: spent) }
        if let notify, today.budgetProblem == nil, let text = SpendNotice.text(today.verdict, estimate: today.total.isEstimate),
            SpendNotice.claim(today.verdict, day: today.day, configDirectory: budgetFile.url.deletingLastPathComponent())
        {
            notify(text)
        }
        return spent
    }

    /// Model APIs a box agent calls: Claude, Codex (API and ChatGPT plan),
    /// Gemini, OpenRouter, OpenCode's gateway. Sign-in and other hosts
    /// stay open, so the owner can still raise the line and resume.
    public static let modelHosts: Set<String> = [
        "api.anthropic.com", "api.openai.com", "chatgpt.com", "generativelanguage.googleapis.com",
        "openrouter.ai", "opencode.ai", "api.x.ai", "api.mistral.ai", "api.deepseek.com",
    ]

    public static func isModelHost(_ host: String) -> Bool {
        modelHosts.contains(host.lowercased())
    }
}

extension EgressProxy {
    /// While `spent` says so, new tunnels to model APIs are refused
    /// (`budget-spent`). Set once, when the box's proxy starts.
    public func refuseModelCalls(when spent: @escaping @Sendable () -> Bool) {
        modelCallsRefused.withLock { $0 = spent }
    }

    /// The box's proxy, refusing model calls past today's line (`rv budget`).
    func budgeted(_ line: SpendLine? = SpendLine.live()) -> EgressProxy {
        if let line { refuseModelCalls(when: line.isSpent) }
        return self
    }
}
