@testable import RVEngine
import RVDomain
import Testing

/// A secret file's name is no read of it where the command says to leave
/// that file out: rv's own stop tells an agent to do just that.
@Suite("Secret paths: names a command leaves out")
struct SecretPathGuardLeftOutTests {
    @Test(arguments: [
        "grep -rn KEY . --exclude=.env",
        "grep -rn KEY --exclude='.env' --exclude=.env.local .",
        "grep -rn KEY --exclude-dir=.aws .",
        "ag --hidden KEY --ignore=.env",
        "rg --hidden KEY -g '!.env'",
        "ggrep -rn KEY . --exclude=.env",
        "grep -rn KEY . | grep -v '\\.env'",
        "grep -rn KEY . | grep -v '^\\./\\.env$'",
        "grep -rn KEY . | grep -v '\\.env\\|node_modules'",
        "grep -rn KEY . | grep -vE '\\.env|node_modules'",
        "git status --short | grep -v '\\.env$'",
        "find . -type f ! -name '.env*' -exec cat {} +",
        "find . -type f -not -name .env -exec cat {} \\;",
        "find . -type f -not -path './.env' -exec cat {} +",
        "find . -type f \\( ! -name '.env*' \\) -exec cat {} +",
        "find . -type f ! \\( -name '.env*' -o -name '.npmrc' \\) -exec cat {} +",
        "find . -type f ! \\( -name '.env*' -o -name '.npmrc' \\) -exec sh -c 'cat $1' _ {} \\;",
        "find . -name .env -prune -o -type f -exec cat {} +",
        "find . -type f ! -iname '.ENV' -exec grep -n KEY {} +",
        "fd -H -E .env -t f -X cat",
        "fd -H -t f --exclude .env -X cat",
        "fd -H --exclude=.env -t f -X cat",
        "diff -r -x .env a b",
        "diff -r --exclude=.env a b",
        "tree -a -I '.env|node_modules'",
        "rsync -a --exclude .env src/ dst/",
        "rsync -av --delete --exclude=.env --exclude .env.local src/ dst/",
        "tar czf out.tgz --exclude=.env .",
        "zip -r out.zip . -x .env '.env*'",
    ])
    func leftOut_isNoRead(_ command: String) throws {
        let decision = try decision(command)
        #expect(decision == .allow, "\(command) \(decision)")
    }

    /// The same words where the file is read after all, or may be.
    @Test(arguments: [
        "grep -rn KEY .env --exclude=.env",
        "grep -e --exclude=.env .env",
        "grep -rn KEY . --exclude-from=.env",
        "grep -v '\\.env$' .env",
        "cat .env | grep -v '\\.env$'",
        "grep -v foo \\\n.env",
        "find . -name .env -exec cat {} \\;",
        "find . ! ! -name .env -exec cat {} \\;",
        "find . -not ! -name .env -exec cat {} \\;",
        "find . ! \\( ! -name .env \\) -exec cat {} \\;",
        "find . ! -name .env -o -exec cat {} \\;",
        "find . ! -name .env -exec echo {} \\; -o -exec cat {} \\;",
        "fi\\nd . ! -name .env -exec echo {} \\; -o -exec cat {} \\;",
        "fi\\nd . \\( ! -name .env -o \\( -name .env \\) \\) -exec cat {} +",
        "find . -iname .env ! -name .env -exec cat {} \\;",
        "find . ! -name .env -exec cat .env \\;",
        "find .env ! -name .env -exec cat {} \\;",
        "find . -empty -name .env -exec cat {} \\;",
        "find . ! -regex '.*env' -exec cat {} \\;",
        "fd -t f -X cat -E .env",
        "fd KEY -E .env -x cat .env",
        "diff -U --exclude .env a",
        "diff -r --exclude .env -- a .env",
        "tar -cf --exclude .env",
        "tar czf out.tgz src --exclude .env",
        "rsync --rsh --exclude .env dst/",
        "rsync -e --exclude .env dst/",
        "zip -r out.zip . -x a.log -q .env",
        "python3 tool.py --exclude .env",
    ])
    func readAfterAll_staysStopped(_ command: String) throws {
        guard case .deny(let deny) = try decision(command) else {
            Issue.record("\(command) ran")
            return
        }
        #expect(deny.ruleID.pack == .coreSecrets, "\(command)")
    }

    private func decision(_ command: String) throws -> Decision {
        let packs = dayOnePackIDs.map { id in
            PackSnapshot(
                id: id, name: id.rawValue, description: "", keywords: ["reset"], safe: [],
                destructive: [DestructiveRule(name: "x", pattern: #"reset\s+--hard"#, severity: .high, reason: "x")])
        }
        return evaluate(
            EvaluationRequest(command: ShellCommand(rawValue: command), enabledPacks: dayOnePackIDs),
            packs: packs,
            secretPaths: SecretPathDecider(catalog: .dayOne, safety: .normal, allowPaths: .empty, home: nil),
            engine: ICUPatternEngine(),
            compiled: try CompiledPacks<ICUCompiledPattern>.compile(packs: packs, using: ICUPatternEngine())
        ).decision
    }
}
