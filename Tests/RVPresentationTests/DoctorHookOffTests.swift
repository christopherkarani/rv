import Foundation
import RVDomain
import RVPresentation
import Testing

/// The words for an agent whose own settings keep rv's hook off.
@Suite("Hook off words")
struct DoctorHookOffTests {
    static let cases: [(host: HookHost, off: HookOff, why: String, fix: String, isCommand: Bool)] = [
        (.claude, .setting("disableAllHooks", file: "~/.claude/settings.json"),
         "disableAllHooks in ~/.claude/settings.json keeps rv's hook off.",
         "take disableAllHooks out of ~/.claude/settings.json", false),
        (.claude, .organization("allowManagedHooksOnly", file: "/etc/claude-code/managed-settings.json"),
         "allowManagedHooksOnly in /etc/claude-code/managed-settings.json keeps rv's hook off. Your organization manages that file.",
         "ask whoever manages that file to let rv's hook run", false),
        (.claude, .variable("CLAUDE_CODE_SIMPLE"),
         "CLAUDE_CODE_SIMPLE is set, and Claude Code starts without hooks then.",
         "start Claude Code without CLAUDE_CODE_SIMPLE", false),
        (.claude, .otherFolder(variable: "CLAUDE_CONFIG_DIR", folder: "~/work"),
         "CLAUDE_CONFIG_DIR sends Claude Code to ~/work, and rv's hook isn't there.",
         "start Claude Code without CLAUDE_CONFIG_DIR", false),
        (.claude, .refused(file: "~/.claude/settings.json", why: "Invalid or malformed JSON"),
         "Claude Code refuses ~/.claude/settings.json, and rv's hook with it: Invalid or malformed JSON",
         "fix it, then check with: claude doctor", false),
        (.hermes, .refused(file: "~/.hermes/config.yaml", why: "it isn't valid YAML"),
         "Hermes refuses ~/.hermes/config.yaml, and rv's hook with it: it isn't valid YAML",
         "repair ~/.hermes/config.yaml", false),
        (.codex, .untrusted(changed: false),
         "Codex runs a hook only once you trust it, and you haven't trusted rv's yet.",
         "in Codex, type /hooks and trust rv", false),
        (.codex, .untrusted(changed: true),
         "rv's hook changed since you trusted it, so Codex skips it until you trust it again.",
         "in Codex, type /hooks and trust rv", false),
        (.codex, .switchedOff, "rv's hook is switched off in Codex's own list.",
         "in Codex, type /hooks and switch rv's hook on", false),
        (.codex, .notListed, "Codex lists no hook of rv's: its hooks are switched off.",
         "in ~/.codex/config.toml, under [features], set hooks = true", false),
        (.hermes, .notListed, "Hermes doesn't list rv's plugin.", "rv setup", true),
        (.openclaw, .pluginOff,
         "rv's plugin is installed, and OpenClaw keeps a new plugin off until it is turned on.",
         "openclaw plugins enable rv-guard", true),
    ]

    @Test(arguments: cases.indices)
    func eachReasonHasItsWordsAndItsFix(_ index: Int) {
        let (host, off, why, fix, isCommand) = Self.cases[index]
        #expect(HookOffWords.why(host, off) == why)
        #expect(HookOffWords.fix(host, off) == fix)
        #expect(HookOffWords.fixIsCommand(host, off) == isCommand)
        let check = DoctorMoreCheck.hookOff(host, off)
        #expect(check.id == "hook-not-asked-\(host.rawValue)")
        #expect(check.row == .agents && check.severity == .fail)
        #expect(check.what == "\(host.agentName) isn't asking rv")
        #expect(check.body.joined(separator: " ") == why)
        #expect(check.fix == fix && check.fixIsCommand == isCommand)
    }

    /// Only the agent's own command is one yes; a file a person wrote, an
    /// organization's or a trust question is theirs.
    @Test func onlyAPluginThatIsOffIsOneYes() {
        for (host, off, _, _, _) in Self.cases {
            let check = DoctorMoreCheck.hookOff(host, off)
            #expect(check.tier == (off == .pluginOff ? .oneYes : .you))
            #expect(check.action == (off == .pluginOff ? .turnOnPlugin(host) : nil))
        }
        #expect(DoctorCheckAction.turnOnPlugin(.openclaw).step == "Turn on rv's plugin in OpenClaw")
        #expect(DoctorCheckAction.turnOnPlugin(.hermes).tier == .oneYes)
    }

    @Test func setupsOneLine() {
        #expect(HookOffWords.closingLine(.codex, .untrusted(changed: false)) == "Codex asks once: in Codex, type /hooks and trust rv")
        #expect(HookOffWords.closingLine(.codex, .untrusted(changed: true)) == "Codex asks again: in Codex, type /hooks and trust rv")
        #expect(HookOffWords.closingLine(.hermes, .pluginOff) == "Hermes isn't asking rv: hermes plugins enable rv-guard")
    }

    @Test func foldersThatSwitchHooksOff() throws {
        #expect(DoctorMoreCheck.hookOffFolders([]) == nil)
        let one = try #require(DoctorMoreCheck.hookOffFolders([("~/app", ".claude/settings.json")]))
        #expect(one.what == "Claude Code isn't asking rv in 1 folder")
        #expect(one.body == ["~/app: disableAllHooks in .claude/settings.json"])
        #expect(one.fix == "take disableAllHooks out of ~/app/.claude/settings.json")
        let many = try #require(DoctorMoreCheck.hookOffFolders((1...7).map { ("~/a\($0)", ".claude/settings.local.json") }))
        #expect(many.what == "Claude Code isn't asking rv in 7 folders")
        #expect(many.body.count == 6 && many.body.last == "and 2 more")
        #expect(many.severity == .fail && many.tier == .you)
    }

    @Test func anAgentThatDoesntSayIsAWarningNotAFailure() {
        for host in [HookHost.claude, .codex, .hermes, .openclaw] {
            let check = DoctorMoreCheck.hookUnknown(host)
            #expect(check.id == "hook-unknown-\(host.rawValue)")
            #expect(check.severity == .warn && check.tier == .info && check.action == nil)
            #expect(check.what == "\(host.agentName) didn't say whether it runs rv's hook")
        }
    }

    // MARK: - Proofs

    static func model(_ outcomes: [HookHost: HookProofOutcome]) -> DoctorViewModel {
        var model = DoctorRepairTests.model()
        model.proofs = outcomes.map { HookProofResult(host: $0.key, outcome: $0.value, milliseconds: 40) }
            .sorted { $0.host.rawValue < $1.host.rawValue }
        return model
    }

    /// Writing the hook again changes nothing for an agent that never asks it.
    @Test func aHookNobodyAsksIsNotAFailedHook() {
        let unasked = Self.model([.claude: .proved, .codex: .notAsked])
        #expect(unasked.isHealthy == false)
        #expect(unasked.failedProofs.isEmpty)
        #expect(DoctorRepair.plan(unasked) == nil)
        let failed = Self.model([.claude: .timedOut, .codex: .notAsked])
        #expect(failed.failedProofs.map(\.host) == [.claude])
        #expect(DoctorRepair.plan(failed) == .setup)
    }

    @Test func whenAnAgentLastAsked() {
        let asked = [HookHost.claude: DoctorAsked(at: Date(timeIntervalSince1970: 0), words: "today at 12:04")]
        #expect(DoctorProofWords.asked(.claude, in: asked) == "last asked rv today at 12:04")
        #expect(DoctorProofWords.asked(.codex, in: asked) == "hasn't asked rv in 7 days")
        #expect(DoctorProofWords.asked(.codex, in: nil) == nil)
    }

    @Test func jsonSaysWhenEachAgentLastAsked() throws {
        func proofs(_ asked: [HookHost: DoctorAsked]?) throws -> [String] {
            var model = Self.model([.claude: .proved, .codex: .notAsked])
            model.asked = asked
            let payload = doctorRobotPayload(from: model)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try (payload.proofs ?? []).map { String(decoding: try encoder.encode($0), as: UTF8.self) }
        }
        #expect(try proofs([.claude: DoctorAsked(at: Date(timeIntervalSince1970: 0), words: "x")]) == [
            #"{"host":"claude","last_asked":"1970-01-01T00:00:00Z","ms":40,"outcome":"proved","proved":true}"#,
            #"{"host":"codex","last_asked":null,"ms":40,"outcome":"not-asked","proved":false}"#,
        ])
        // rv keeps no log, or doctor didn't look: nothing is claimed.
        #expect(try proofs(nil) == [
            #"{"host":"claude","ms":40,"outcome":"proved","proved":true}"#,
            #"{"host":"codex","ms":40,"outcome":"not-asked","proved":false}"#,
        ])
    }
}
