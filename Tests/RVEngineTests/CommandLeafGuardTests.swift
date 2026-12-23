import RVDomain
import Testing
@testable import RVEngine

/// The guard against the command table: every row of `CommandLeaf` is
/// judged the way its power says, typed and in a script a shell runs.
@Suite("rv self-protection guard: the command table")
struct CommandLeafGuardTests {
    private static func isHeld(_ line: String) -> Bool {
        SelfProtectionGuard.weakensPolicy(ShellCommand(rawValue: line))
    }

    /// `line` as a program read from stdin, and as one sent to another shell.
    private static func scripts(_ line: String) -> [String] {
        ["echo '\(line)' | sh", "ssh localhost \(line)", "python3 -c 'import os; os.system(\"\(line)\")'"]
    }

    @Test("an owner's command is held, typed and in a script", arguments: CommandLeaf.allCases.filter { $0.power == .loosens })
    func ownersCommandIsHeld(leaf: CommandLeaf) {
        for line in ["rv \(leaf.rawValue)", "rv \(leaf.rawValue) x", "/usr/local/bin/rv \(leaf.rawValue) x"] {
            #expect(Self.isHeld(line), "\(line)")
            for script in Self.scripts(line) { #expect(Self.isHeld(script), "\(script)") }
        }
    }

    @Test("a command that is not the owner's runs", arguments: CommandLeaf.allCases.filter {
        $0.power != .loosens && $0.power != .depends
    })
    func otherCommandsRun(leaf: CommandLeaf) {
        #expect(Self.isHeld("rv \(leaf.rawValue)") == false)
    }

    /// Where the words decide, one line that is held and one that runs. A
    /// new `.depends` row fails `everyRowHasExamples` until it has both.
    private static let examples: [CommandLeaf: (held: [String], open: [String])] = [
        .box: (["done", "close demo", "default on"], ["claude", "default"]),
        .term: ([""], ["--once"]),
        .review: (["off"], ["", "on"]),
        .tune: ([""], ["--json"]),
        .packsDisable: (["core"], ["core --propose"]),
        .protect: (["git off"], ["git", "git off --propose"]),
        .policyDraft: (["--save"], [""]),
        .policyRollback: (["--save"], [""]),
        .setup: (["--observe"], [""]),
        .`init`: (["--varlock .env.schema"], ["", "--varlock .env.schema --dry-run"]),
        .upgrade: (["", "--undo", "--plain", "--list --undo"], ["--list", "--rehearse", "--list --plain"]),
        .allowlistAdd: (["x"], ["x --propose"]),
        .allowlistAddCommand: (["x"], ["x --propose"]),
        .safety: (["relaxed"], ["strict", "relaxed --propose"]),
        .hostMode: (["claude observe", "claude off"], ["claude block"]),
        .pause: (["1h"], ["", "--end"]),
        .observe: (["on"], [""]),
        .auto: (["off"], ["", "on"]),
        .loginConnect: (["github", "github --stdin"], [""]),
        .loginLogout: (["github"], [""]),
        .usage: (["off", "500", "500 a day", "+10 today", "--json off"], ["", "--json"]),
        .auditForward: (["--to https://example.com", "--install"], [""]),
        .secretsImport: ([".env"], [".env --dry-run"]),
        .mcpAdd: (["cursor"], ["cursor --preview"]),
        .mcpRemove: (["cursor"], ["cursor --preview"]),
        .mcpSetup: (["--host cursor", "--host cursor --undo"], []),
        .mcpOnboard: (["--host cursor"], ["--host cursor --dry-run"]),
        .mcpConnect: (["linear --forget"], ["linear"]),
    ]

    private static func line(_ leaf: CommandLeaf, _ words: String) -> String {
        words.isEmpty ? "rv \(leaf.rawValue)" : "rv \(leaf.rawValue) \(words)"
    }

    @Test func everyRowHasExamples() {
        #expect(Set(Self.examples.keys) == Set(CommandLeaf.allCases.filter { $0.power == .depends }))
        #expect(Self.examples.values.allSatisfy { $0.held.isEmpty == false })
    }

    @Test("its words decide, and a script does not hide them", arguments: CommandLeaf.allCases.filter { $0.power == .depends })
    func wordsDecide(leaf: CommandLeaf) throws {
        let example = try #require(Self.examples[leaf])
        for held in example.held.map({ Self.line(leaf, $0) }) {
            #expect(Self.isHeld(held), "\(held)")
            for script in Self.scripts(held) { #expect(Self.isHeld(script), "\(script)") }
        }
        for open in example.open.map({ Self.line(leaf, $0) }) {
            #expect(Self.isHeld(open) == false, "\(open)")
        }
    }

    /// Reading the usage and the kept versions stays open in a script, with
    /// a redirection's digits next to it.
    @Test(arguments: [
        "echo rv usage | sh",
        "echo 'rv usage --json' | sh",
        "ssh localhost 'rv usage 2>&1'",
        "ssh localhost 'rv usage 2>/dev/null; sleep 5'",
        "echo 'rv upgrade --list' | sh",
        "ssh localhost rv upgrade --rehearse",
        "echo 'cd ~/src/rv; npm upgrade' | sh",
        "echo 'cd ~/src/rv && gh auth login' | sh",
        "printf 'rv %s' status | sh",
        "ssh localhost 'rv status; brew upgrade'",
        "ssh localhost \"cd $DIR/rv && npm upgrade\"",
        "ssh localhost 'rv log $DAYS; df -h; free --usage'",
    ])
    func readsInAScriptStayOpen(command: String) {
        #expect(Self.isHeld(command) == false, "\(command)")
    }

    /// A redirection or another spelling of the script does not hide one.
    @Test(arguments: [
        "echo 'rv usage +10>/dev/null' | sh",
        "echo 'rv usage >/dev/null 500 a day' | sh",
        "echo 'rv usage 2>&1 500 a day' | sh",
        "echo 'rv >/dev/null upgrade' | sh",
        "echo 'rv upgrade 2>&1 --undo' | sh",
        "sh <<< 'rv upgrade'",
        "sh <<< rv\\ upgrade",
        "echo 'cd ~/src/rv; rv usage $30 a day' | sh",
        "echo 'rv --json usage off' | sh",
        "node -e 'const f = () => \"rv upgrade --undo\"; require(\"child_process\").execSync(f())'",
    ])
    func aRedirectionDoesNotHideIt(command: String) {
        #expect(Self.isHeld(command), "\(command)")
    }

    /// Neither does a word the script takes from elsewhere on the line.
    @Test(arguments: [
        "printf 'rv %s' upgrade | sh",
        "printf 'rv %s' 'upgrade --undo' | sh",
        "printf 'rv %s\\n' 'usage off' | sh",
        "printf 'rv usage %s' off | sh",
        "echo 'rv $V' | V=upgrade sh",
        "echo 'rv \"${V}\"' | V=upgrade sh",
        "echo 'rv usage \"$V\"' | V=off sh",
        "awk '{system(\"rv \" $0)}' <<< upgrade",
        "rv run --all -- rv upgrade",
        "rv run --all -- rv usage off",
    ])
    func aPlaceholderDoesNotHideIt(command: String) {
        #expect(Self.isHeld(command), "\(command)")
    }

    /// An option in front of the last word does not hide the command.
    @Test(arguments: [
        "rv policy --json apply x",
        "rv workspace --workspace /tmp/x close",
        "rv mcp --json custodian uninstall",
        "rv mcp custodian --purge uninstall",
        "rv secrets --json hook uninstall",
        "rv --json keep NAME",
        "$RV mcp custodian uninstall",
        "RV KEEP name",
    ])
    func anOptionInFrontDoesNotHideIt(command: String) {
        #expect(Self.isHeld(command), "\(command)")
    }

    @Test func theLongestSpellingNamesTheCommand() {
        #expect(CommandLeaf.named(by: ["policy", "ceiling", "set", "x"]) == .policyCeilingSet)
        #expect(CommandLeaf.named(by: ["setup", "keys"]) == .setupKeys)
        #expect(CommandLeaf.named(by: ["setup", "--host"]) == .setup)
        #expect(CommandLeaf.named(by: ["policy"]) == nil)
        #expect(CommandLeaf.named(by: [String]()) == nil)
    }
}
