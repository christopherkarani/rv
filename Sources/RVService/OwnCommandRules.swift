import RVDomain
import RVEngine
import RVPolicy

/// The owner's rules for a spelled-out command ("never run vercel remove",
/// `PolicyPredicate.command`): any program a command launches is held to
/// them, in a chain, a pipe or a shell's `-c` too. They only ever stop.
enum OwnCommandRules {
    /// `result`, or a stop by the first rule `command` breaks. A stop the
    /// packs or rv already gave stays as it is.
    static func tighten(_ result: EvaluationResult, command: ShellCommand, rules: [TypedRule]) -> EvaluationResult {
        guard case .allow = result.decision, let rule = broken(by: command, rules: rules) else { return result }
        return VerdictFloor.hold(result, EvaluationResult(
            outcome: .deny(Deny(ruleID: rule.id, reason: reason(rule)), matched: nil),
            matchingView: result.matchingView, analysis: result.analysis))
    }

    /// The first rule `command` breaks. A rule of this kind that doesn't
    /// deny (a hand-edited file) stops all the same.
    static func broken(by command: ShellCommand, rules: [TypedRule]) -> TypedRule? {
        let own = rules.filter { $0.predicate.isRestrictOnly && $0.verdict != .allow }
        guard own.isEmpty == false else { return nil }
        let launched = launchedCommands(command.rawValue).map(program)
        return own.first { rule in launched.contains { matches(rule.predicate, argv: $0) } }
    }

    static func matches(_ predicate: PolicyPredicate, command: String) -> Bool {
        launchedCommands(command).map(program).contains { matches(predicate, argv: $0) }
    }

    private static func matches(_ predicate: PolicyPredicate, argv: [String]) -> Bool {
        guard case .command(let words) = predicate else { return false }
        return PolicyMatch.matches(words: words, argv: argv)
    }

    private static func reason(_ rule: TypedRule) -> String {
        guard case .command(let words) = rule.predicate else { return "Your rule stops this command." }
        return "Your rule: never run \(DisplayedText.field(words.joined(separator: " ")))."
    }

    /// `npx vercel@latest remove` runs `vercel remove`: what a package
    /// runner starts, without its version.
    private static func program(_ argv: [String]) -> [String] {
        guard let head = argv.first else { return argv }
        var rest = argv.dropFirst()
        switch head {
        case "npx", "bunx", "pnpx", "uvx": break
        case "pnpm", "yarn", "bun", "npm":
            guard let sub = rest.first, ["dlx", "exec", "x"].contains(sub) else { return argv }
            rest = rest.dropFirst()
        default: return argv
        }
        rest = rest.drop { $0.hasPrefix("-") }
        guard let package = rest.first else { return argv }
        let name = package.split(separator: "/").last.map(String.init) ?? package
        return [name.split(separator: "@").first.map(String.init) ?? name] + rest.dropFirst()
    }
}
