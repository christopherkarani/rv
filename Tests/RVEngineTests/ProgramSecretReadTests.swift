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
            // rv's settings: a program may write what it names (Chris,
            // 22 Dec 2026, "Run them": key files and config.json still stop).
            "python3 -c \"print(open('/Users/u/.config/rv/config.json').read())\"",
            "python3 -c \"open('/Users/u/.config/rv/config.json','w').write('{}')\"",
            "python3 - <<'E'\nprint(open('/Users/u/.config/rv/mcp.json').read())\nE",
            "python3 -c \"import os; [print(p) for p in os.walk('/Users/u/.config/rv')]\"",
            "python3 -c \"import glob; print(glob.glob('/Users/u/.config/rv/*.jsonl'))\"",
            "python3 -c \"print(open('/Users/u/.config/rv/microvm/kernel/vmlinux','rb').read(4))\"",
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
            "python3 - <<'EOF'\nimport json,glob\nfor f in sorted(glob.glob('/Users/u/.config/rv/decisions/*.jsonl')): print(f)\nEOF",
            "node -e \"console.log(require('fs').readFileSync(process.env.HOME+'/.config/rv/decisions/2026-12-21.jsonl','utf8'))\"",
            "python3 -c \"import os; [print(p) for p in os.walk('/Users/u/.config/rv/decisions')]\"",
            "python3 -c \"print(open('/Users/u/.config/rv/audit.jsonl').read())\"",
            "python3 -c \"print(open('/Users/u/.config/rv/rvd.log').read())\"",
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

    /// Only rv's logs count as quiet inside its config folder: the
    /// decisions folder, and `.jsonl`/`.log` files that hold no key.
    @Test func rvLogNames() {
        // `runtime-sessions.jsonl` holds no key (Chris, 22 Dec 2026 13:31Z,
        // "Yes, keep only key files"); the workspace log keeps its token.
        for name in [
            "decisions", "decisions/", "decisions/2026-12-21.jsonl", "decisions/*.jsonl", "audit.jsonl", "rvd.log",
            "runtime-sessions.jsonl",
        ] {
            #expect(ProgramSecretRead.isRVLogName(name), "\(name)")
        }
        for name in [
            "", "config.json", "mcp.json", "seats.json", "workspace-sessions.jsonl",
            "microvm/kernel/vmlinux", "*.jsonl", "decisions/../seats.json", "secrets/x.log", "auth.log",
        ] {
            #expect(ProgramSecretRead.isRVLogName(name) == false, "\(name)")
        }
    }

    /// The quoted heredoc bodies an interpreter reads as its program are
    /// split from the shell around them; a data body is blanked too, and an
    /// unquoted body (its `$(…)` runs as shell) or a body fed to a shell
    /// stays in the shell text.
    @Test func interpreterHeredocProgramsSplit() throws {
        let two = "cd /tmp && python3 - <<'E' | head\nprint(open('/Users/u/.config/rv/rvd.log').read())\nE\n"
            + "node - <<'F'\nconsole.log(1)\nF\necho done"
        let split = try #require(DataHeredocs.interpreterPrograms(two))
        #expect(split.programs == ["print(open('/Users/u/.config/rv/rvd.log').read())", "console.log(1)"])
        #expect(split.shell == "cd /tmp && python3 - <<'E' | head\n\nE\nnode - <<'F'\n\nF\necho done")
        for kept in [
            "python3 - <<E\nprint(1)\n$(cat ~/.config/rv/seats.json)\nE",
            "bash <<'E'\ncat ~/.config/rv/seats.json\nE",
            "cat <<'E' | python3\nprint(1)\nE",
        ] {
            let split = DataHeredocs.interpreterPrograms(kept)
            #expect(split?.programs.isEmpty ?? true, "\(kept)")
            #expect(split.map { $0.shell.contains("seats.json") || $0.shell.contains("print(1)") } ?? true, "\(kept)")
        }
    }

    /// The engine stays an honest classifier: a heredoc program that names
    /// rv's logs is still `home-rv-config` there; only the lean route lets
    /// it run (`HostStopList`).
    @Test func engineStillNamesRVConfigInHeredocProgram() {
        let command = ShellCommand(
            rawValue: "python3 - <<'EOF'\nimport json,glob\nfor f in sorted(glob.glob('/Users/u/.config/rv/decisions/*.jsonl')): print(f)\nEOF")
        let folded = SecretPathDecider.dayOne.fold(
            EvaluationResult(outcome: .plain, matchingView: Normalize.matchingView(of: command)), command: command)
        guard case .deny(let deny, _) = folded.outcome else {
            Issue.record("expected home-rv-config, got \(folded.outcome)")
            return
        }
        #expect(deny.ruleID.rawValue == "core.secrets:home-rv-config")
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
