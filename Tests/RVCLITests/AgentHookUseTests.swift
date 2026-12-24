import Foundation
import RVDomain
import RVPresentation
import RVService
import Synchronization
import Testing
@testable import RVCLI

/// What each agent says about rv's hook. The reports here are the agents'
/// own output (Claude Code 2.1.357, Codex 0.180.0, Hermes 0.19.0, OpenClaw
/// 2026.12.18), cut to the lines that matter.
@Suite("Agent hook use")
struct AgentHookUseTests {
    /// Agents on one made-up machine: files by path, programs by name, and
    /// what each program prints.
    struct World: Sendable {
        var files: [String: String] = [:]
        var environment: [String: String] = [:]
        var installed: Set<String> = ["claude", "codex", "hermes", "openclaw"]
        var printed: [String: String] = [:]
        var errors: [String: String] = [:]

        var agents: AgentHookUse {
            let world = self
            return AgentHookUse(
                home: "/home/u", environment: environment, claudeManaged: "/etc/claude-code",
                read: { world.files[$0].map { Data($0.utf8) } },
                names: { folder in
                    world.files.keys.filter { $0.hasPrefix(folder + "/") }.map { String($0.dropFirst(folder.count + 1)) }
                },
                program: { world.installed.contains($0) ? "/bin/\($0)" : nil },
                ask: { question in
                    let name = String(question.argv[0].dropFirst("/bin/".count))
                    return HookProver.Run(
                        stdout: world.printed[name] ?? "", stderr: world.errors[name] ?? "", end: .exited(0))
                })
        }

        func use(_ host: HookHost) -> HookUse { agents.use(of: host) }
    }

    // MARK: - Claude Code

    static let settings = "/home/u/.claude/settings.json"
    static let shown = "~/.claude/settings.json"

    static func report(_ refusals: String...) -> String {
        """
        Claude Code doctor

        Running: npm-global (2.1.357)
        Auto-updates: enabled

        """ + (refusals.isEmpty ? "" : "\nInvalid settings\n" + refusals.joined(separator: "\n") + "\n  Suggested fix: fix it\n")
            + "\nThis machine\n- Shell start: not timed\n"
    }

    static func claude(_ settings: String = "{}", files: [String: String] = [:], report: String = report()) -> World {
        World(files: files.merging([Self.settings: settings]) { $1 }, printed: ["claude": report])
    }

    @Test func claudeWithNothingAgainstItRunsTheHook() {
        #expect(Self.claude().use(.claude) == .on)
        // A key that isn't true, and a variable that is switched off.
        #expect(Self.claude(#"{"disableAllHooks":false,"env":{"CLAUDE_CODE_SIMPLE":"0","CLAUDE_CONFIG_DIR":""}}"#).use(.claude) == .on)
    }

    static let switches: [(settings: String, off: HookOff)] = [
        (#"{"disableAllHooks":true}"#, .setting("disableAllHooks", file: shown)),
        (#"{"env":{"CLAUDE_CODE_SIMPLE":"1"}}"#, .setting("env.CLAUDE_CODE_SIMPLE", file: shown)),
        (#"{"env":{"CLAUDE_CODE_SAFE_MODE":"true"}}"#, .setting("env.CLAUDE_CODE_SAFE_MODE", file: shown)),
        (#"{"env":{"CLAUDE_CONFIG_DIR":"/tmp/other"}}"#, .setting("env.CLAUDE_CONFIG_DIR", file: shown)),
    ]

    @Test(arguments: switches.indices)
    func aSettingThatKeepsClaudesHooksOff(_ index: Int) {
        let (settings, off) = Self.switches[index]
        #expect(Self.claude(settings).use(.claude) == .off(off))
    }

    /// The organization's file wins over the person's, both ways.
    @Test func anOrganizationsSwitchWins() {
        let main = "/etc/claude-code/managed-settings.json"
        let later = "/etc/claude-code/managed-settings.d/50-hooks.json"
        #expect(Self.claude(files: [main: #"{"disableAllHooks":true}"#]).use(.claude)
            == .off(.organization("disableAllHooks", file: main)))
        #expect(Self.claude(files: [later: #"{"allowManagedHooksOnly":true}"#]).use(.claude)
            == .off(.organization("allowManagedHooksOnly", file: later)))
        // A later file turns an earlier one's switch off again.
        #expect(Self.claude(files: [main: #"{"disableAllHooks":true}"#, later: #"{"disableAllHooks":false}"#]).use(.claude) == .on)
        #expect(Self.claude(#"{"disableAllHooks":true}"#, files: [main: #"{"disableAllHooks":false}"#]).use(.claude) == .on)
    }

    @Test func aVariableThatSendsClaudeElsewhereOrStartsItBare() {
        var world = Self.claude()
        world.environment = ["CLAUDE_CONFIG_DIR": "/home/u/work-claude"]
        #expect(world.use(.claude) == .off(.otherFolder(variable: "CLAUDE_CONFIG_DIR", folder: "~/work-claude")))
        world.environment = ["CLAUDE_CONFIG_DIR": "/home/u/.claude/", "CLAUDE_CODE_SIMPLE": "0"]
        #expect(world.use(.claude) == .on)
        world.environment = ["CLAUDE_CODE_SAFE_MODE": "1"]
        #expect(world.use(.claude) == .off(.variable("CLAUDE_CODE_SAFE_MODE")))
    }

    /// Claude Code's own lines about refusals that cost rv's hook: the whole
    /// file, an entry beside rv's, or `hooks` itself.
    static let costly: [(line: String, why: String)] = [
        (": Invalid or malformed JSON", "Invalid or malformed JSON"),
        (": Settings file could not be read: EACCES: permission denied, open '\(settings)'",
         "Settings file could not be read: EACCES: permission denied, open '\(settings)'"),
        (" › statusLine: Expected object, but received string", "statusLine: Expected object, but received string"),
        (" › disableAllHooks: Expected boolean, but received string", "disableAllHooks: Expected boolean, but received string"),
        (#" › hooks: "hooks" must be an object mapping event names to matcher arrays; received array. This field was ignored."#,
         #"hooks: "hooks" must be an object mapping event names to matcher arrays; received array. This field was ignored."#),
        (" › hooks.PreToolUse.8: Invalid hook matcher (matcher: Invalid input: expected string, received number) — a "
            + "PreToolUse/PermissionRequest hook that cannot be loaded may be what guards the permissions declared beside "
            + "it, so nothing it sits in is applied until the entry is fixed or removed.",
         "hooks.PreToolUse.8: Invalid hook matcher (matcher: Invalid input: expected string, received number)"),
    ]

    @Test(arguments: costly.indices)
    func aRefusalThatCostsTheHook(_ index: Int) {
        let (line, why) = Self.costly[index]
        #expect(Self.claude(report: Self.report("- " + Self.settings + line)).use(.claude)
            == .off(.refused(file: Self.shown, why: why)))
    }

    /// Lines about one entry Claude Code leaves out, or about another file.
    static let harmless = [
        #"- \#(settings) › permissions.allow: Invalid permission rule "Bash(" was skipped: Malformed Tool(content) rule."#,
        "- \(settings) › hooks.Stop.0: Hook matcher \"hooks\" must be an array of hook entries; received a string; matcher ignored.",
        #"- \#(settings) › hooks.NoSuchEvent: Unknown hook event "NoSuchEvent" was ignored. Valid events: PreToolUse, Stop"#,
        "- /home/u/app/.claude/settings.json: Invalid or malformed JSON",
    ]

    @Test(arguments: harmless)
    func aRefusalThatCostsNothing(_ line: String) {
        #expect(Self.claude(report: Self.report(line)).use(.claude) == .on)
        // Another one after it still counts.
        let broken = "- \(Self.settings) › statusLine: Expected object, but received string"
        #expect(Self.claude(report: Self.report(line, broken)).use(.claude)
            == .off(.refused(file: Self.shown, why: "statusLine: Expected object, but received string")))
    }

    /// An older Claude Code prints something else, or nothing.
    @Test(arguments: ["", "Raw mode is not supported on the current process.stdin"])
    func aClaudeThatDoesntReportGivesNoAnswer(_ text: String) {
        #expect(Self.claude(report: text).use(.claude) == .noAnswer)
        // Its settings are read either way.
        #expect(Self.claude(#"{"disableAllHooks":true}"#, report: text).use(.claude)
            == .off(.setting("disableAllHooks", file: Self.shown)))
    }

    @Test func noClaudeOnThisMachineIsNothingToAsk() {
        var world = Self.claude()
        world.installed = []
        #expect(world.use(.claude) == .cannotAsk)
    }

    /// A refusal is the agent's own text: one line, no escapes, bounded.
    @Test func aRefusalIsSafeToPrint() {
        let long = String(repeating: "x", count: 400)
        let line = "- /home/u/.claude/settings.json › a\u{1B}[31mb: Expected \(long)"
        guard case .off(.refused(_, let why)) = Self.claude(report: Self.report(line)).use(.claude) else {
            Issue.record("not refused")
            return
        }
        #expect(why.count == 160)
        #expect(why.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control })
    }

    /// The current folder counts with the folders above it, the others are
    /// the ones Claude Code knows. The local file wins over the shared one.
    @Test func projectFoldersThatSwitchHooksOff() {
        let on = #"{"disableAllHooks":true}"#, off = #"{"disableAllHooks":false}"#
        var world = Self.claude(files: [
            "/home/u/.claude.json": #"{"projects":{"/home/u/a":{},"/home/u/b":{},"/home/u/c":{},"/srv/d":{}}}"#,
            "/home/u/a/.claude/settings.json": on,
            "/home/u/b/.claude/settings.json": on,
            "/home/u/b/.claude/settings.local.json": off,
            "/home/u/c/.claude/settings.json": off,
            "/home/u/c/.claude/settings.local.json": on,
            "/srv/d/.claude/settings.json": on,
            "/home/u/repo/.claude/settings.local.json": on,
            // The person's own folder is not a project here.
            "/home/u/.claude/settings.local.json": on,
        ])
        let found = world.agents.claudeFoldersWithoutHooks(current: "/home/u/repo/src/deep")
        #expect(found.map(\.folder) == ["~/repo", "~/a", "~/c"])
        #expect(found.map(\.file) == [".claude/settings.local.json", ".claude/settings.json", ".claude/settings.local.json"])
        #expect(world.agents.claudeFoldersWithoutHooks(current: "/srv/d").map(\.folder) == ["/srv/d", "~/a", "~/c"])
        // An organization's `false` beats every folder's `true`.
        world.files["/etc/claude-code/managed-settings.json"] = off
        #expect(world.agents.claudeFoldersWithoutHooks(current: "/home/u/repo").isEmpty)
    }

    // MARK: - Codex

    static let adapter = "/home/u/.codex/hooks/rv-guard.py"

    static func hook(_ trust: String, enabled: Bool = true, event: String = "preToolUse", command: String = adapter) -> String {
        #"{"key":"k","eventName":"\#(event)","matcher":"^Bash$","command":"/usr/bin/python3 \#(command)","enabled":\#(enabled),"trustStatus":"\#(trust)"}"#
    }

    static func codex(_ hooks: [String], warnings: String = "[]", errors: String = "[]") -> World {
        World(printed: ["codex": """
            {"id":0,"result":{"userAgent":"rv/0.180.0"}}
            {"method":"remoteControl/status/changed","params":{}}
            {"id":1,"result":{"data":[{"cwd":"/home/u","hooks":[\(hooks.joined(separator: ","))],"warnings":\(warnings),"errors":\(errors)}]}}

            """])
    }

    @Test func codexRunsATrustedHook() {
        #expect(Self.codex([Self.hook("trusted"), Self.hook("trusted")]).use(.codex) == .on)
        #expect(Self.codex([Self.hook("managed")]).use(.codex) == .on)
        // Another tool's hook may be waiting for trust.
        #expect(Self.codex([Self.hook("untrusted", command: "/x.py"), Self.hook("trusted")]).use(.codex) == .on)
    }

    @Test func codexSkipsAHookItWasntToldToTrust() {
        #expect(Self.codex([Self.hook("untrusted")]).use(.codex) == .off(.untrusted(changed: false)))
        // One of rv's two groups changed with an upgrade.
        #expect(Self.codex([Self.hook("trusted"), Self.hook("modified")]).use(.codex) == .off(.untrusted(changed: true)))
        #expect(Self.codex([Self.hook("trusted", enabled: false)]).use(.codex) == .off(.switchedOff))
        // A word this rv doesn't know is no answer, never a yes.
        #expect(Self.codex([Self.hook("quarantined")]).use(.codex) == .noAnswer)
    }

    @Test func codexListsNoHookOfRVs() {
        #expect(Self.codex([]).use(.codex) == .off(.notListed))
        #expect(Self.codex([Self.hook("trusted", event: "postToolUse")]).use(.codex) == .off(.notListed))
        #expect(Self.codex([], warnings: #"["failed to parse hooks config /home/u/.codex/hooks.json: expected value"]"#).use(.codex)
            == .off(.refused(
                file: "~/.codex/hooks.json", why: "failed to parse hooks config /home/u/.codex/hooks.json: expected value")))
        #expect(Self.codex([], errors: #"[{"path":"/home/u/.codex/config.toml","message":"invalid type: string"}]"#).use(.codex)
            == .off(.refused(file: "~/.codex/config.toml", why: "invalid type: string")))
    }

    @Test func aCodexThatCantBeAsked() {
        // From before hook trust: it knows no such method.
        #expect(World(printed: ["codex": #"{"id":1,"error":{"code":-32600,"message":"unknown variant"}}"#]).use(.codex) == .cannotAsk)
        #expect(World(printed: ["codex": "not json"]).use(.codex) == .noAnswer)
        #expect(World(installed: []).use(.codex) == .cannotAsk)
        var moved = Self.codex([Self.hook("trusted")])
        moved.environment = ["CODEX_HOME": "/home/u/alt"]
        #expect(moved.use(.codex) == .off(.otherFolder(variable: "CODEX_HOME", folder: "~/alt")))
    }

    // MARK: - Hermes

    @Test func hermesListsItsPlugins() {
        func world(_ status: String) -> World {
            World(printed: ["hermes": """
                note: a newer version is available
                [{"name":"other","status":"enabled"},{"name":"rv-guard","status":"\(status)"}]

                """])
        }
        #expect(world("enabled").use(.hermes) == .on)
        #expect(world("not enabled").use(.hermes) == .off(.pluginOff))
        #expect(world("disabled").use(.hermes) == .off(.pluginOff))
        #expect(World(printed: ["hermes": "[]"]).use(.hermes) == .off(.notListed))
        #expect(World(printed: ["hermes": "Usage: hermes plugins"]).use(.hermes) == .noAnswer)
        #expect(World(installed: []).use(.hermes) == .cannotAsk)
    }

    /// Hermes says so on stderr and goes on with defaults. Turning the
    /// plugin on now would replace the whole file.
    @Test func hermesWithABrokenConfigIsNeverToldToWriteIt() {
        var world = World(printed: ["hermes": #"[{"name":"rv-guard","status":"not enabled"}]"#])
        world.errors = ["hermes": "hermes config: Failed to parse /home/u/.hermes/config.yaml: mapping values are not allowed"]
        #expect(world.use(.hermes) == .off(.refused(file: "~/.hermes/config.yaml", why: "it isn't valid YAML")))
    }

    // MARK: - OpenClaw

    @Test func openClawsSettingsSayWhetherItLoadsThePlugin() {
        let file = "/home/u/.openclaw/openclaw.json"
        func world(_ settings: String) -> World { World(files: [file: settings]) }
        #expect(world("{ plugins: { entries: { 'rv-guard': { enabled: true, }, }, }, } // mine").use(.openclaw) == .on)
        #expect(world("{}").use(.openclaw) == .off(.pluginOff))
        #expect(world(#"{"plugins":{"entries":{"rv-guard":{"enabled":false}}}}"#).use(.openclaw) == .off(.pluginOff))
        #expect(World().use(.openclaw) == .off(.pluginOff))
        #expect(world(#"{"plugins":{"enabled":false,"entries":{"rv-guard":{"enabled":true}}}}"#).use(.openclaw)
            == .off(.setting("plugins.enabled", file: "~/.openclaw/openclaw.json")))
        #expect(world(#"{"plugins":{"deny":["rv-guard"],"entries":{"rv-guard":{"enabled":true}}}}"#).use(.openclaw)
            == .off(.setting("plugins.deny", file: "~/.openclaw/openclaw.json")))
        #expect(world("{ plugins: ").use(.openclaw)
            == .off(.refused(file: "~/.openclaw/openclaw.json", why: "it isn't valid JSON5")))
    }

    /// Part of the settings may sit in another file: rv can't tell from this
    /// one alone that the plugin is off.
    @Test func openClawSettingsThatIncludeAnotherFile() {
        let file = "/home/u/.openclaw/openclaw.json"
        #expect(World(files: [file: "{ $include: './base.json5' }"]).use(.openclaw) == .noAnswer)
        #expect(World(files: [file: "{ plugins: { $include: ['./a.json5'] } }"]).use(.openclaw) == .noAnswer)
        #expect(World(files: [file: "{ $include: './b.json5', plugins: { entries: { 'rv-guard': { enabled: true } } } }"])
            .use(.openclaw) == .on)
    }

    // MARK: - All of them

    @Test func theAgentsRVCantAskSaySo() {
        for host in [HookHost.grok, .pi, .opencode, .cursor, .antigravity, .muse] {
            #expect(World().use(host) == .cannotAsk)
        }
    }

    @Test func everyAgentIsAskedOnce() {
        let asked = Mutex<[String]>([])
        var agents = World(printed: ["claude": Self.report(), "hermes": "[]"]).agents
        let ask = agents.ask
        agents.ask = { question in
            asked.withLock { $0.append(question.argv.joined(separator: " ")) }
            return ask(question)
        }
        let uses = agents.uses(of: [.claude, .codex, .hermes, .grok])
        #expect(uses == [.claude: .on, .codex: .noAnswer, .hermes: .off(.notListed), .grok: .cannotAsk])
        #expect(asked.withLock { $0.sorted() }
            == ["/bin/claude doctor", "/bin/codex app-server", "/bin/hermes plugins list --user --json"])
    }
}
