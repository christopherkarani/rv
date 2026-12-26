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

    /// The owner's commands, written out here a second time: the tests below
    /// take their cases from the table, so a row that turns into another power
    /// would only move from one test to the next.
    @Test func theOwnersCommandsAreThese() {
        #expect(CommandLeaf.allCases.filter { $0.power == .loosens }.map(\.rawValue).sorted() == [
            "allow-once mint", "allow-once redeem", "browser", "connect link", "egress approve", "keep", "keys find",
            "keys remove", "keys rotate", "managed sign", "mcp approve", "mcp custodian install", "mcp custodian uninstall", "mcp trust",
            "packs new", "policy apply", "policy ceiling set", "proposals approve", "proposals reject",
            "rule keep", "rule undo", "secrets edit", "secrets hook uninstall", "secrets oauth-reset",
            "secrets remove", "secrets set", "setup keys", "uninstall", "workspace close",
            "workspace download", "workspace upload",
        ])
    }

    /// So a new row is held in a script from its first day, though its words
    /// are not among `scriptWeakeningWords`.
    @Test("a script's rv is read against the table", arguments: CommandLeaf.allCases.filter { $0.power != .depends })
    func scriptsReadTheTable(leaf: CommandLeaf) {
        #expect(namesOwnersCommand("rv \(leaf.rawValue)") == (leaf.power == .loosens))
    }

    /// The parser's second names, which the table does not know
    /// (`CommandLeafTreeTests.secondNames` lists them all).
    @Test(arguments: [
        "rv proposals decline x", "rv packs off core", "echo rv proposals decline x | sh",
        "rv keys forget x", "rv keys rm x", "rv keys delete x", "echo rv keys forget x | sh", "echo rv keys rm x | sh",
        "rv mcp forget x", "rv mcp rm x", "rv mcp delete x", "echo rv mcp rm x | sh", "rv agents claude off",
    ])
    func aSecondNameIsHeld(command: String) {
        #expect(Self.isHeld(command), "\(command)")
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
        .policyResetLog: (["--save", "$S"], ["", "--json"]),
        .setup: (["--observe"], [""]),
        .`init`: (["--varlock .env.schema"], ["", "--varlock .env.schema --dry-run"]),
        .upgrade: (["", "--undo", "--plain", "--list --undo"], ["--list", "--rehearse", "--list --plain"]),
        .allowlistAdd: (["x"], ["x --propose"]),
        .allowlistAddCommand: (["x"], ["x --propose"]),
        .safety: (["relaxed"], ["strict", "relaxed --propose"]),
        .hostMode: (["claude observe", "claude off"], ["claude block"]),
        .hooks: (["claude off", "claude watch", "all on", "$AGENT on"], ["", "claude", "claude on", "fix"]),
        .pause: (["1h"], ["", "--end"]),
        .observe: (["on"], [""]),
        .auto: (["off"], ["", "on"]),
        .loginConnect: (["github", "github --stdin"], [""]),
        .loginLogout: (["github"], [""]),
        .usage: (["off", "500", "500 a day", "+10 today", "--json off"], ["", "--json"]),
        .auditForward: (["--to https://example.com", "--install"], [""]),
        .secretsImport: ([".env"], [".env --dry-run"]),
        .mcpAdd: (["cursor"], ["cursor --preview"]),
        .mcpFix: (["", "linear"], ["--preview", "linear --preview"]),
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
        "ssh localhost 'ls ~/src/rv $OTHER && brew upgrade'",
    ])
    func readsInAScriptStayOpen(command: String) {
        #expect(Self.isHeld(command) == false, "\(command)")
    }

    /// The help page of any command stays open, however many words it has.
    @Test("asking for a command's help page runs nothing", arguments: CommandLeaf.allCases)
    func helpStaysOpen(leaf: CommandLeaf) {
        #expect(Self.isHeld("rv \(leaf.rawValue) --help") == false)
        #expect(Self.isHeld("rv \(leaf.rawValue) -h") == false)
    }

    @Test(arguments: [
        "rv mcp custodian install x --help",
        "rv policy ceiling set x --help",
        "rv allow-once mint rm x --help",
        "ssh localhost 'rv upgrade `--help`'",
        "ssh localhost 'rv upgrade # --help'",
        "ssh localhost 'rv upgrade; echo --help'",
        "ssh localhost 'rv upgrade <<< --help'",
        "ssh localhost 'rv upgrade --help; rv upgrade'",
    ])
    func aHelpFlagElsewhereDoesNotOpenIt(command: String) {
        #expect(Self.isHeld(command), "\(command)")
    }

    /// What a script does after rv is not read as rv's words.
    @Test(arguments: [
        "ssh localhost 'rv upgrade --help'",
        "ssh localhost rv upgrade --help",
        "echo 'rv upgrade --help' | sh",
        "ssh localhost 'rv upgrade -h | head'",
        "ssh localhost 'rv usage && $CMD'",
        "ssh localhost 'rv usage; 7z x a.7z'",
        "ssh localhost 'rv usage | $PAGER'",
        "ssh localhost 'rv usage\n7z x a.7z'",
        "printf 'rv usage\\n7z x a.7z' | sh",
        "python3 -c 'import subprocess; print(subprocess.check_output([\"rv\",\"usage\"])[:500])'",
        "ssh localhost 'make; rv=$?; [ $rv -eq 0 ] || exit $rv; brew upgrade'",
        "ssh localhost 'rv=$(make test); echo $rv; brew upgrade'",
        "python3 -c 'import os; assert os.system(\"rv usage\") == 0'",
        "ssh localhost 'cd ~/src/rv && upgrade'",
        "ssh localhost 'git commit -m \"fix(rv): upgrade the parser\"'",
        "ssh localhost 'rv log ${DAYS:-7}; df -h'",
        "ssh localhost 'cp -rv ${SRC:-a} b'",
        "ssh localhost 'rv status; echo ${'",
    ])
    func theNextCommandIsNotRVs(command: String) {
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
        "ssh localhost 'rv usage --json off'",
        "ssh localhost 'rv usage \\\n off'",
        "ssh localhost '$(which rv) upgrade --undo'",
        "ssh localhost '$(which rv) usage off'",
        "python3 -c 'import subprocess; subprocess.run([\"rv\"]+[\"usage\",\"off\"])'",
        "python3 -c 'import subprocess\nsubprocess.run([\"rv\",\n  \"usage\",\n  \"off\"])'",
        "perl -e 'system(\"rv \" . \"upgrade\")'",
        "perl -e 'system(\"rv \" . \"usage \" . \"off\")'",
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

    /// A variable that may be rv, or that never closes, does not hide rv.
    @Test(arguments: [
        "ssh localhost '${BIN:-/opt/rv/rv} auth github logout'",
        "ssh localhost '${BIN:-/opt/rv/rv} auth github login --stdin'",
        "tmux new -d '${BIN:-/opt/rv/rv} auth github logout'",
        "ssh localhost '${BIN:-/usr/local/bin/rv} upgrade --undo'",
        "ssh localhost '${BIN:-/opt/rv/rv} usage $AMOUNT'",
        "ssh localhost '${RV:-rv} usage off'",
        "ssh localhost '${BIN:-rv} usage off'",
        "ssh localhost '${BIN:-rv} uninstall'",
        "ssh localhost '${BIN-rv} uninstall'",
        "ssh localhost '${BIN:=rv} upgrade'",
        "ssh localhost '$RV upgrade --undo'",
        "ssh localhost 'rv ${VERB:-upgrade} --undo'",
        "ssh localhost 'rv $(echo upgrade) --undo'",
        "echo '# ${ ; /opt/rv/rv auth github logout' | sh",
        "echo 'echo ${; rv upgrade' | sh",
        "echo 'echo ${; rv usage $AMOUNT' | AMOUNT=off sh",
    ])
    func aVariableDoesNotHideRV(command: String) {
        #expect(Self.isHeld(command), "\(command)")
    }

    /// A text that names rv often is read once, not once per rv.
    @Test func manyPlaceholdersAreReadOnce() {
        let script = "echo '" + String(repeating: "rv $a ", count: 2_000) + "' | sh"
        var held = true
        let took = ContinuousClock().measure { held = Self.isHeld(script) }
        #expect(held == false)
        #expect(took < .seconds(20))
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
        "rv secrets hook $VERB",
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
