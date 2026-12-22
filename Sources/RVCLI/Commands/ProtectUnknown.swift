import Foundation
import RVDomain
import RVEngine
import RVHistory
import RVPacks
import RVPolicy
import RVPresentation
import RVService
import RVTheme
import RVTUI

/// Names `rv protect` has no pack for, answered with what helps: a tool the
/// agents here do run gets the sentence that would stop its worst command,
/// and "secrets" gets the truth, that keys are always protected.
enum ProtectUnknown {
    static let keyWords: Set<String> = ["secrets", "secret", "keys", "logins", "passwords"]

    /// `rv has no Vercel pack yet`, and what the agents ran of it this
    /// week; nil when they didn't run it at all.
    static func seen(_ tool: String, home: HomeDirectory, screen: ProtectScreen, now: Date = Date()) -> String? {
        let program = tool.lowercased()
        guard program.contains(" ") == false else { return nil }
        let directory = RVPolicyPaths.configDirectory(home: home)
        guard DecisionLog.isEnabled(inConfigDirectory: directory) else { return nil }
        var times = 0
        var verbs: [String: Int] = [:]
        for record in DecisionLog(configDirectory: directory).records(since: now.addingTimeInterval(-PackWeek.window), now: now) {
            guard record.tag == nil, let command = record.command, command.lowercased().contains(program) else { continue }
            for argv in launchedCommands(command) where argv.first?.split(separator: "/").last?.lowercased() == program {
                times += 1
                if let verb = verb(argv) { verbs[verb, default: 0] += 1 }
            }
        }
        guard times > 0 else { return nil }
        let ink = screen.ink
        // The one worth stopping leads the list and the rule.
        let ranked = verbs.keys.sorted { (isLossy($0) ? 0 : 1, -(verbs[$0] ?? 0), $0) < (isLossy($1) ? 0 : 1, -(verbs[$1] ?? 0), $1) }
        let name = DisplayedText.field(program.prefix(1).uppercased() + program.dropFirst())
        var lines = ["  \(ink.warn("▲")) \(ink.name("rv has no \(name) pack yet"))", "",
                     "  " + ink.detail("Your agents ran it \(times == 1 ? "once" : "\(times) times") this week\(ranked.isEmpty ? "" : ":")")]
        if ranked.isEmpty == false { lines.append("    " + ranked.prefix(4).map { DisplayedText.field($0) }.joined(separator: ", ")) }
        let worst = ranked.first(where: isLossy) ?? "delete"
        lines += ["", ProtectRenderer.next("rv protect \"never run \(DisplayedText.field(program)) \(DisplayedText.field(worst))\"", "", ink),
                  "", "  " + ink.detail("A sentence like this works for any command.")]
        return lines.joined(separator: "\n") + "\n"
    }

    /// Whether rv knows `program` or this week's agents ran it.
    static func isKnown(_ program: String, home: HomeDirectory, now: Date = Date()) -> Bool {
        if let tools = try? ProtectTools.current(home: home), case .found = tools.resolve(program) { return true }
        return DecisionLog(configDirectory: RVPolicyPaths.configDirectory(home: home))
            .records(since: now.addingTimeInterval(-PackWeek.window), now: now)
            .contains { $0.command?.contains(program) == true }
    }

    /// `rv protect secrets`.
    static func keys(home: HomeDirectory, screen: ProtectScreen) throws {
        let ink = screen.ink
        let observing = ProtectScreen.observing(home: home)
        var steps = screen.steps()
        steps.line("  \(observing ? ink.watched : ink.good("●")) "
            + ink.name(observing ? "rv watches your keys, but nothing stops now" : "Your keys are always protected"))
        steps.line()
        steps.line("  " + ink.detail("Packs for the apps that hold them:"))
        steps.line("    1Password · Vault · Doppler · AWS Secrets")
        steps.line()
        steps.line(ProtectRenderer.next("rv protect 1password", "", ink))
        steps.line(ProtectRenderer.next("rv keys", "the keys rv holds for you", ink))
    }

    /// `env pull` of `vercel env pull .env`: the first plain word, and the
    /// second after a word that only groups others.
    private static func verb(_ argv: [String]) -> String? {
        func isPlain(_ word: String) -> Bool { word.allSatisfy { $0.isASCII && ($0.isLowercase || $0 == "-") } && word.hasPrefix("-") == false }
        let words = argv.dropFirst().drop { $0.hasPrefix("-") }
        guard let first = words.first, isPlain(first), first.isEmpty == false else { return nil }
        let groups: Set<String> = [
            "env", "project", "projects", "domains", "dns", "certs", "alias", "app", "apps", "db", "secret", "secrets",
            "storage", "volume", "volumes", "team", "teams", "token", "tokens", "machine", "machines",
        ]
        guard groups.contains(first), let second = words.dropFirst().first, isPlain(second) else { return first }
        return "\(first) \(second)"
    }

    private static func isLossy(_ verb: String) -> Bool {
        let last = verb.split(separator: " ").last.map(String.init) ?? verb
        return ["remove", "rm", "delete", "destroy", "purge", "drop", "reset", "wipe", "uninstall"].contains(last)
    }
}
