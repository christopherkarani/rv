import RVDomain
import RVPolicy
import Testing
@testable import RVService

/// "never run vercel remove", wherever the command is launched.
@Suite("a rule for any command")
struct OwnCommandRulesTests {
    private static let remove = PolicyPredicate.command(words: ["vercel", "remove"])

    @Test(arguments: [
        "vercel remove", "vercel remove shop", "vercel --scope team remove shop", "/usr/local/bin/vercel remove shop",
        "npx vercel@latest remove shop", "pnpm dlx vercel remove", "cd app && vercel remove --yes shop",
        "sudo sh -c 'vercel remove shop'",
    ])
    func stops(_ command: String) {
        #expect(OwnCommandRules.matches(Self.remove, command: command), "\(command)")
    }

    @Test(arguments: [
        "vercel deploy", "vercel env remove KEY", "vercel ls", "echo 'vercel remove'", "git commit -m 'vercel remove'", "vercelx remove",
    ])
    func runs(_ command: String) {
        #expect(OwnCommandRules.matches(Self.remove, command: command) == false, "\(command)")
    }

    @Test func itOnlyEverStops() {
        let rule = TypedRule(id: RuleID(pack: .typedGit, pattern: "t"), predicate: Self.remove, verdict: .deny, origin: .machine)
        let allowed = EvaluationResult(outcome: .plain, matchingView: MatchingView("vercel remove"))
        guard case .deny(let deny) = OwnCommandRules.tighten(allowed, command: ShellCommand(rawValue: "vercel remove"), rules: [rule]).decision
        else {
            Issue.record("it must stop")
            return
        }
        #expect(deny.reason == "Your rule: never run vercel remove.")
    }
}
