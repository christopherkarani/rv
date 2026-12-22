import RVDomain
import Testing
@testable import RVEngine

/// Reading a key straight from the Keychain, 1Password or Varlock stops;
/// using one without seeing it, or looking up what is there, runs (Chris,
/// 22 Dec 2026).
@Suite("Secret store read guard")
struct SecretStoreReadGuardTests {
    static let reads: [String] = [
        "security find-generic-password -s rv.secrets -a OPENAI_API_KEY -w",
        "security find-generic-password -ws rv.secrets",
        "security find-generic-password -g -s x",
        "/usr/bin/security find-internet-password -s github.com -w",
        "security -v find-generic-password -l x -w ~/Library/Keychains/login.keychain-db",
        "security dump-keychain -d",
        "security export -t identities -f pkcs12 -o out.p12",
        "security export -o out.pem",
        "K=$(security find-generic-password -s x -w) node app.js",
        "curl -H \"Authorization: Bearer $(security find-generic-password -s x -w)\" https://api.example.com",
        "bash -c 'security find-generic-password -s x -w'",
        "sudo security find-generic-password -s x -w",
        "X=security; $X find-generic-password -s x -w",
        "op read op://Private/Stripe/key",
        "op --account my read 'op://Private/Stripe/key'",
        "export K=$(op read op://Private/Stripe/key)",
        "op item get Stripe --reveal",
        "op item get Stripe --fields password --reveal",
        "op item get Stripe --format json",
        "op item get Stripe --format=json | jq .fields",
        "op item get GitHub --otp",
        "op document get key.pem",
        "op inject -i .env.tpl -o .env",
        "ls && op read op://a/b/c",
        "varlock printenv STRIPE_SECRET_KEY",
        "varlock reveal STRIPE_SECRET_KEY",
        "varlock load --format env",
        "varlock load --format=json-full",
        "npx varlock printenv STRIPE_SECRET_KEY",
        "npx -y varlock@latest reveal X",
        "pnpm exec varlock load --format shell",
        "bunx varlock printenv X",
    ]

    static let runs: [String] = [
        "security find-identity -v -p codesigning",
        "security find-generic-password -s rv.secrets",
        // A value that only looks like the flag.
        "security find-generic-password -s wag -a gw",
        "security find-certificate -a -p",
        "security list-keychains",
        "security dump-keychain",
        "security export -t certs -o certs.pem",
        "security cms -D -i embedded.mobileprovision",
        "op item list",
        "op item get Stripe",
        "op item get Stripe --fields username",
        "op run -- npm test",
        "op run --env-file=.env.tpl -- npm run dev",
        "op read --help",
        "op whoami",
        "op signin",
        "varlock load",
        "varlock load --agent",
        "varlock load --agent --format json-full",
        "varlock run -- npm test",
        "varlock scan",
        "varlock init",
        "varlock explain STRIPE_SECRET_KEY",
        "npx varlock run -- node app.js",
        "npm install varlock",
        "npm run security",
        // The name in words, not a command.
        "git commit -m 'stop security find-generic-password -w'",
        "echo 'op read op://a/b/c'",
        "grep -rn 'varlock printenv' docs",
        "cat security/op.md",
        "npm audit --security read",
        "ls -la",
        "$EDITOR notes.txt",
    ]

    @Test(arguments: reads)
    func readingTheValueStops(_ command: String) {
        #expect(SecretStoreReadGuard.readsStore(ShellCommand(rawValue: command)), "\(command)")
    }

    @Test(arguments: runs)
    func everythingElseRuns(_ command: String) {
        #expect(SecretStoreReadGuard.readsStore(ShellCommand(rawValue: command)) == false, "\(command)")
    }

    @Test func theDecisionIsAPinnedSecretsDeny() {
        let command = "op read op://Private/Stripe/key"
        let allowed = EvaluationResult(outcome: .plain, matchingView: MatchingView(command))
        guard case .deny(let deny, _) = SecretPathDecider.dayOne.fold(allowed, command: ShellCommand(rawValue: command)).outcome else {
            Issue.record("expected a deny")
            return
        }
        #expect(deny.ruleID == RuleID(pack: .coreSecrets, pattern: "secret-store-read"))
        // The secrets pack off: this rule is off with it.
        #expect(SecretPathDecider(catalog: .empty).fold(allowed, command: ShellCommand(rawValue: command)) == allowed)
    }

    @Test func aLongOrdinaryCommandIsNotParsedTwice() {
        #expect(SecretStoreReadGuard.mayNameStore("rm " + String(repeating: "-r ", count: 2000)) == false)
        #expect(SecretStoreReadGuard.mayNameStore("npm run dev -- --open") == false)
        #expect(SecretStoreReadGuard.mayNameStore("s\\ecurity x"))
        #expect(SecretStoreReadGuard.mayNameStore("(op read x)"))
    }
}
