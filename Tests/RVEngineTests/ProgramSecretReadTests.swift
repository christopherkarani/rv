import RVDomain
import Testing
@testable import RVEngine

/// A program rv cannot read that names a key or login stops as `cat` of it
/// does (`ProgramSecretRead`, `core.secrets:program-reads-secret`; Chris,
/// 21 Dec 2026, from the PR 806 review).
@Suite("A program that reads a key or login")
struct ProgramSecretReadTests {
    @Test(
        "names a key or login: a hit",
        arguments: [
            "python3 -c \"print(open('/Users/u/.ssh/id_rsa').read())\"",
            "node -e \"require('fs').readFileSync(process.env.HOME+'/.ssh/id_ed25519')\"",
            "python3 - <<'EOF'\nimport os\nprint(open(os.path.expanduser('~/.aws/credentials')).read())\nEOF",
            "perl -e 'print `security find-generic-password -w -s x`'",
            "python3 -c 'from pathlib import Path; print(Path(\"~/.ssh/id_rsa\").expanduser().read_text())'",
            "ruby -e 'puts File.read(Dir.home + \"/.config/gh/hosts.yml\")'",
            "python3 - <<'E'\nimport subprocess\nprint(subprocess.run(['security','find-generic-password','-w','-s','x'],capture_output=True).stdout)\nE",
            "echo \"print(open('/Users/u/.netrc').read())\" | python3",
            "python3 <<< \"print(open('/Users/u/.git-credentials').read())\"",
            // rv's own files that hold a key, token or login.
            "python3 -c \"print(open('/Users/u/.config/rv/seats.json').read())\"",
            "node -e \"require('fs').readdirSync(process.env.HOME+'/.config/rv')\"",
            "python3 -c \"import os; print(open(os.path.expanduser('~/.config/rv/') + n).read())\"",
            "python3 -c \"print(open('/Users/u/.config/rv/decisions/../secrets.json').read())\"",
        ])
    func hit(_ command: String) {
        #expect(ProgramSecretRead.reads(ShellCommand(rawValue: command), unread: false), "\(command)")
    }

    @Test(
        "quiet: no key or login named",
        arguments: [
            "python3 -c \"import os; print(os.environ['HOME'])\"",
            "node -e \"console.log(process.env.PATH)\"",
            "python3 -c 'import os; print(os.environ.get(\"PATH\"))'",
            "python3 -c \"print(open('.env.example').read())\"",
            "python3 -c \"print(open('/Users/u/.config/rv/decisions/2026-12-21.jsonl').read())\"",
            "python3 -c \"print(open('/Users/u/.config/rv/config.json').read())\"",
            "node -e 'console.log(1)'",
            "python3 - <<'EOF'\nprint(1)\nEOF",
            // A path no program reads: `cat` of it is the reader's to judge.
            "ls ~/.ssh",
        ])
    func quiet(_ command: String) {
        #expect(ProgramSecretRead.reads(ShellCommand(rawValue: command), unread: false) == false, "\(command)")
    }

    /// What rv could not read is scanned whole.
    @Test func unreadCommandIsScannedWhole() {
        let command = ShellCommand(rawValue: "eval \"$X\" ~/.aws/credentials")
        #expect(ProgramSecretRead.reads(command, unread: true))
        #expect(ProgramSecretRead.reads(command, unread: false) == false)
    }

    /// Every path `cat` stops on also stops inside a program rv can't read
    /// (PR 806 review: `.config/gcloud` was missing from a hand list). In
    /// rv's config folder only a file holding a key counts (pack fix 1).
    @Test func everyCataloguedSecretPathIsAHit() {
        for rule in SecretPathCatalog.dayOne.rules {
            let path: String
            switch rule.kind {
            case .basename(let name): path = "/Users/x/p/" + name
            case .envVariant: path = "/Users/x/p/.env.local"
            case .homeSuffix(let parts) where parts == [".config", "rv"]: path = "/Users/x/.config/rv/seats.json"
            case .homeSuffix(let parts), .hostAuth(let parts): path = "/Users/x/" + parts.joined(separator: "/") + "/f"
            }
            let program = "python3 -c 'print(open(\"\(path)\").read())'"
            #expect(ProgramSecretRead.reads(ShellCommand(rawValue: program), unread: false), "\(rule.pattern): \(program)")
        }
        let gcloud = "python3 -c 'from pathlib import Path; "
            + "print(Path.home().joinpath(\".config/gcloud/application_default_credentials.json\").read_text())'"
        #expect(ProgramSecretRead.reads(ShellCommand(rawValue: gcloud), unread: false))
    }

    @Test func pastTheCap_isAHit() {
        #expect(ProgramSecretRead.names(String(repeating: "x", count: ProgramSecretRead.maxScanned + 1)))
    }

    @Test func theStopIsNamed() {
        let result = ProgramSecretRead.verdict(matchingView: MatchingView("python3 -c x"))
        #expect(result.decision == .deny(Deny(ruleID: ProgramSecretRead.ruleID, reason: ProgramSecretRead.reason)))
        #expect(ProgramSecretRead.ruleID.rawValue == "core.secrets:program-reads-secret")
    }
}
