import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// `rv keys stripe`: what one key can do, who used it, where, and what was
/// refused (approved page, 21 Dec 2026).
enum KeyPage {
    struct Input: Sendable {
        var service: KeyService
        /// Its kept keys, in secrets.json's order.
        var secrets: [SecretDefinition]
        var use: KeyUse
        var needs: [KeysBoard.Need] = []
        var projects: [String] = []
    }

    private static let label = 12

    static func lines(
        _ input: Input, ink: Ink, width: Int = 80, now: Date = Date(), calendar: Calendar = .current
    ) -> [String] {
        let service = input.service
        let title = KeysBoard.field(service.title)
        let uses = input.secrets.map { ($0, input.use[$0.name]) }
        let trouble = input.needs.first { $0.next.hasPrefix("rv keys rotate") }
        var lines = [
            ink.header(
                "keys · \(title)", state: trouble == nil ? .on : .watching, right: trouble == nil ? "working" : trouble?.why,
                width: width),
            "",
        ]
        func row(_ word: String, _ text: String) {
            lines.append("  " + MCPGlance.pad(ink.detail(word), label - 2) + text)
        }
        for (index, (name, who)) in keyRows(service, input.secrets).enumerated() {
            row(index == 0 ? "Keys" : "", name + who)
        }
        for reach in reaches(service, input.secrets) {
            for (index, line) in Ink.wrapped(reach.can, width: width - label, maxLines: 3).enumerated() {
                row(index == 0 ? "Can" : "", line)
            }
            if let cannot = reach.cannot { row("Can't", cannot) }
        }
        let week = (0..<7).map { day in uses.reduce(0) { $0 + $1.1.days[day] } }
        let calls = week.reduce(0, +)
        if calls > 0 {
            var agents: [String: Int] = [:]
            for (_, use) in uses { for agent in use.agents { agents[agent.name, default: 0] += agent.calls } }
            let who = agents.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(3)
                .map { " · \(KeysBoard.field($0.key)) \($0.value)" }.joined()
            let spark = ink.spark(week)
            row("Used", (spark.isEmpty ? "" : spark + "  ") + MCPServerPage.calls(calls) + ink.detail(who))
        } else if let last = uses.compactMap(\.1.last).max() {
            row("Used", KeysGlance.day(last, now: now, calendar: calendar))
        } else {
            row("Used", "not yet")
        }
        if input.projects.isEmpty == false {
            row("Projects", input.projects.prefix(4).joined(separator: ", ") + (input.projects.count > 4 ? " +\(input.projects.count - 4)" : ""))
        }
        lines.append("")
        let word = KeysBoard.typed(service)
        let refused = uses.reduce(0) { $0 + $1.1.refusedToday }
        if let (secret, use) = uses.first(where: { $0.1.refusal != nil }), let refusal = use.refusal {
            let words = KeyReach.refusal(service, rule: refusal.rule)
            let who = refusal.by.map(KeysBoard.field) ?? "an agent"
            let paired = input.secrets.contains { $0.name == KeyPair.live(secret.name) }
            lines.append(ink.bar(
                .warn, ink.warn("\(refused) refused today") + "  " + ink.detail(KeysBoard.field("\(who) tried to \(words.does)"))))
            let about = paired ? "  " + ink.detail("test key only") : ""
            lines.append(ink.bar(.warn, "\(ink.hintMark) \(ink.command("rv keys \(word) allow \(words.allow)"))" + about))
            lines.append("")
        }
        lines.append("  " + MCPGlance.hint("rv keys rotate \(word)", "swap it, running agents keep going", ink))
        return lines
    }

    /// `test  agents use this one`, `live  only you, never an agent`; or
    /// each name with who it is for.
    static func keyRows(_ service: KeyService, _ secrets: [SecretDefinition]) -> [(String, String)] {
        let names = secrets.map(\.name)
        if names.contains(where: KeyPair.isLive) {
            return secrets.map { secret in
                KeyPair.isLive(secret.name)
                    ? (MCPGlance.pad("live", 10), "only you, never an agent") : (MCPGlance.pad("test", 10), "agents use this one")
            }
        }
        let width = (names.map(\.count).max() ?? 0) + 2
        return secrets.map { secret in
            let who = secret.agents == [KeyAddRun.ownerOnly] ? "only you" : secret.agents.map { MCPAdoptText.spelledList($0.map(KeysBoard.field)) + " only" }
                ?? (service.id == "github" ? KeyBook.note(service, kept: [secret.name]) : nil) ?? "every agent"
            return (MCPGlance.pad(KeysBoard.field(secret.name), width), who)
        }
    }

    /// The distinct things its keys can do; keys that reach the same are
    /// said once.
    static func reaches(_ service: KeyService, _ secrets: [SecretDefinition]) -> [KeyReach.Words] {
        var seen: [KeyReach.Words] = []
        for secret in secrets where KeyPair.isLive(secret.name) == false || secrets.count == 1 {
            let words = KeyReach.words(service, secret.delivery)
            if seen.contains(words) == false { seen.append(words) }
        }
        return seen
    }
}
