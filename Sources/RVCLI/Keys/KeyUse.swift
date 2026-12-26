import Foundation
import RVHistory
import RVIsolation
import RVSecrets

/// What each kept key did this week, from the calls the gateway already
/// logs (`secret.use`). Holds no value; reads none.
struct KeyUse: Equatable, Sendable {
    struct Refusal: Equatable, Sendable {
        /// `POST /v1/refunds`, only while today's rules still refuse it.
        var rule: String
        var by: String?
    }

    struct Key: Equatable, Sendable {
        /// Seven days, today last.
        var days = [Int](repeating: 0, count: 7)
        /// This week's calls by who made them, most first.
        var agents: [(name: String, calls: Int)] = []
        var last: Date?
        var lastBy: String?
        /// Today's calls the key's rules refused.
        var refusedToday = 0
        var refusal: Refusal?

        var week: Int { days.reduce(0, +) }

        static func == (lhs: Key, rhs: Key) -> Bool {
            lhs.days == rhs.days && lhs.last == rhs.last && lhs.lastBy == rhs.lastBy
                && lhs.refusedToday == rhs.refusedToday && lhs.refusal == rhs.refusal
                && lhs.agents.elementsEqual(rhs.agents, by: ==)
        }
    }

    var keys: [String: Key] = [:]

    subscript(_ name: String) -> Key { keys[name] ?? Key() }

    static func read(
        _ secrets: [SecretDefinition], events: [AuditEvent], now: Date, calendar: Calendar = .current
    ) -> KeyUse {
        let uses = events.filter { $0.kind == .secretUse }
        var labels: [String: String] = [:]
        for event in uses where event.detail["event"] == "staged" {
            guard let runtime = event.runtime, let label = event.agent ?? event.detail["command"] else { continue }
            labels[runtime] = label
        }
        let today = calendar.startOfDay(for: now)
        var use = KeyUse()
        for secret in secrets {
            let calls = uses.filter { $0.subject == secret.name && KeysGlance.isCall($0) }.sorted { $0.time < $1.time }
            guard let last = calls.last else { continue }
            var key = Key()
            key.last = last.time
            key.lastBy = last.runtime.flatMap { labels[$0] }
            var agents: [String: Int] = [:]
            for call in calls {
                guard let day = calendar.dateComponents([.day], from: calendar.startOfDay(for: call.time), to: today).day,
                    (0..<7).contains(day)
                else { continue }
                key.days[6 - day] += 1
                if let who = call.runtime.flatMap({ labels[$0] }) { agents[who, default: 0] += 1 }
                if day == 0, call.detail["refusal"] == "outsideAllowRules" { key.refusedToday += 1 }
            }
            key.agents = agents.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { (name: $0.key, calls: $0.value) }
            if key.refusedToday > 0, let rules = KeyReach.rules(secret.delivery),
                let refused = KeysGlance.stillRefused(
                    calls, allow: rules, basePath: KeysGlance.basePath(secret.delivery), secret: secret.name, now: now)
            {
                key.refusal = Refusal(rule: refused.rule, by: refused.by.flatMap { labels[$0] })
            }
            use.keys[secret.name] = key
        }
        return use
    }
}
