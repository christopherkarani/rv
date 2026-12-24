import Foundation
import RVDomain
import RVIsolation
import RVSecrets
import RVTheme

/// `rv keys stripe`: which key it is, what it can do, where it goes, who
/// used it, who needs it, and what was refused (approved page, 22 Dec 2026).
enum KeyPage {
    struct Input: Sendable {
        var service: KeyService
        /// Its kept keys, in secrets.json's order.
        var secrets: [SecretDefinition]
        var use: KeyUse
        var facts = KeyFacts()
        /// Whether the last four characters may show.
        var endings = false
        var needs: [KeysBoard.Need] = []
        var users = KeyUsers()
    }

    private static let label = 13

    /// The page without its last line, which says what to do next: a
    /// command in print, the keys that work on the open screen.
    static func body(
        _ input: Input, ink: Ink, width: Int = 80, now: Date = Date(), calendar: Calendar = .current
    ) -> [String] {
        let service = input.service
        let title = KeysBoard.field(service.title)
        let uses = input.secrets.map { ($0, input.use[$0.name]) }
        let trouble = input.needs.first { $0.next.hasPrefix("rv keys rotate") }
        let health = KeyHealth.of(input.secrets, use: input.use, facts: input.facts)
        let bad = trouble?.why ?? (health.turnedDown ? "\(KeysBoard.field(service.answersAs)) turned it down" : nil)
        var lines = [
            ink.header(
                "keys · \(title)", state: bad != nil ? .watching : health.tried ? .on : .off,
                right: bad ?? health.corner(now: now, calendar: calendar), width: width),
            "",
        ]
        func row(_ word: String, _ text: String) {
            lines.append("  " + MCPGlance.pad(ink.detail(word), label - 2) + text)
        }
        for (word, text) in keyRows(input, ink: ink, now: now, calendar: calendar) { row(word, text) }
        for reach in reaches(service, input.secrets) {
            for (index, line) in Ink.wrapped(reach.can, width: width - label, maxLines: 3).enumerated() {
                row(index == 0 ? "Can" : "", line)
            }
            if let cannot = reach.cannot { row("Can't", cannot) }
        }
        let sites = MCPFixText.unique(input.secrets.compactMap { KeyReach.sendsTo($0.delivery) }.map(KeysBoard.field))
        if sites.isEmpty == false { row("Goes to", sites.joined(separator: ", ") + ink.detail(" and nowhere else")) }
        let calls = uses.reduce(0) { $0 + $1.1.week }
        if calls > 0 {
            var agents: [String: Int] = [:]
            for (_, use) in uses { for agent in use.agents { agents[agent.name, default: 0] += agent.calls } }
            let who = agents.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.prefix(3)
                .map { agents.count == 1 ? " · \(KeysBoard.field($0.key))" : " · \(KeysBoard.field($0.key)) \($0.value)" }.joined()
            row("Used", MCPServerPage.calls(calls) + " this week" + ink.detail(who))
        } else {
            row("Used", health.last.map { KeysGlance.day($0, now: now, calendar: calendar) } ?? "not yet")
        }
        row("Needed by", input.users.neededBy(ink: ink) ?? "nothing")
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
        return lines
    }

    static func lines(
        _ input: Input, ink: Ink, width: Int = 80, now: Date = Date(), calendar: Calendar = .current
    ) -> [String] {
        let word = KeysBoard.typed(input.service)
        return body(input, ink: ink, width: width, now: now, calendar: calendar) + [
            "  " + MCPGlance.hint("rv keys rotate \(word)", "swap it, running agents keep going", ink),
            "  " + MCPGlance.hint("rv keys remove \(word)", "take it off this Mac", ink),
        ]
    }

    /// `Test  …p7dc · added 3 Dec · agents use this one`: one row for each
    /// value rv keeps. Names that read the same value are one key.
    private static func keyRows(_ input: Input, ink: Ink, now: Date, calendar: Calendar) -> [(String, String)] {
        var seen = Set<String>()
        let secrets = input.secrets.filter { seen.insert(KeyFacts.item($0)).inserted }
        let paired = secrets.contains { KeyPair.isLive($0.name) }
        let signIn = input.service.id == "chatgpt"
        return secrets.enumerated().map { index, secret in
            let fact = input.facts[secret]
            var parts: [String] = []
            if input.endings, signIn == false, let ending = fact?.ending { parts.append("…\(KeysBoard.field(ending))") }
            // Two keys with nothing else to tell them apart go by their names.
            if secrets.count > 1, paired == false { parts.append(KeysBoard.field(secret.name)) }
            if let added = fact?.added {
                let day = calendar.isDate(added, inSameDayAs: now) ? "today" : KeysGlance.day(added, now: now, calendar: calendar)
                parts.append("\(signIn ? "signed in" : "added") \(day)")
            }
            if let who = who(secret, paired: paired) { parts.append(who) }
            if parts.isEmpty { parts.append(signIn ? "signed in" : KeysBoard.field(secret.name)) }
            let word = paired ? (KeyPair.isLive(secret.name) ? "Live" : "Test") : index == 0 ? (secrets.count > 1 ? "Keys" : "Key") : ""
            let rest = parts.dropFirst().map { " · " + $0 }.joined()
            return (word, parts[0] + ink.detail(rest))
        }
    }

    /// Who may use one key, where that is not simply every agent.
    private static func who(_ secret: SecretDefinition, paired: Bool) -> String? {
        if secret.agents == [KeyAddRun.ownerOnly] { return "only you" }
        if let agents = secret.agents { return MCPAdoptText.spelledList(agents.map(KeysBoard.field)) + " only" }
        return paired ? (KeyPair.isLive(secret.name) ? "agents too" : "agents use this one") : nil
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
