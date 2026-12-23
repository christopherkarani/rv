import Foundation
import RVDomain
import RVFileStore
import RVPolicy
import RVPresentation
import RVService
import Synchronization

/// What one agent says about rv's hook.
enum HookUse: Equatable, Sendable {
    /// It runs the hook.
    case on
    /// Its own settings keep the hook from running.
    case off(HookOff)
    /// It is installed and gave no answer rv can read.
    case noAnswer
    /// rv knows no way to ask it, or found no program to ask.
    case cannotAsk
}

/// What doctor learned from the agents and from rv's own log about them.
struct AgentAnswers: Sendable {
    var uses: [HookHost: HookUse] = [:]
    /// Project folders whose own settings switch Claude Code's hooks off.
    var claudeFoldersOff: [(folder: String, file: String)] = []
    /// When each agent last asked rv about a call of its own, over the last
    /// `DoctorAsked.days` days. Nil where doctor did not look.
    var lastAsked: [HookHost: Date]? = nil
}

/// Asks each agent whether it runs rv's hook. A hook that stops `rm -rf ~`
/// when rv runs it (`HookProver`) guards nothing while the agent's own
/// settings keep the agent from calling it, and only the agent knows that:
/// Claude Code drops a whole settings file over one bad value, Codex skips
/// a hook it was not told to trust, Hermes and OpenClaw keep a new plugin
/// off. Read-only and offline: every program runs behind a dead proxy.
///
/// Read from, and tried on, Claude Code 2.1.357, Codex 0.180.0, Hermes
/// 0.19.0 and OpenClaw 2026.12.18.
struct AgentHookUse: Sendable {
    /// How long one agent may take. Hermes needs about a second.
    static let patience: Duration = .seconds(5)

    var home: String
    /// The environment agents are started from, as far as rv sees it.
    var environment: [String: String]
    /// Where an organization keeps Claude Code's settings on this system.
    var claudeManaged: String
    /// A regular file's bytes; nil when it isn't there or can't be read.
    var read: @Sendable (String) -> Data?
    /// The names in a folder; empty when there is none.
    var names: @Sendable (String) -> [String]
    /// A program's absolute path, by name.
    var program: @Sendable (String) -> String?
    var ask: @Sendable (ProgramQuestion) -> HookProver.Run

    /// What each of `hosts` says, all asked at once. Blocking.
    func uses(of hosts: [HookHost]) -> [HookHost: HookUse] {
        let found = Mutex<[HookHost: HookUse]>([:])
        DispatchQueue.concurrentPerform(iterations: hosts.count) { index in
            let use = self.use(of: hosts[index])
            found.withLock { $0[hosts[index]] = use }
        }
        return found.withLock { $0 }
    }

    func use(of host: HookHost) -> HookUse {
        switch host {
        case .claude: claude()
        case .codex: codex()
        case .hermes: hermes()
        case .openclaw: openClaw()
        case .grok, .pi, .opencode, .cursor, .antigravity, .muse: .cannotAsk
        }
    }

    // MARK: - Claude Code

    /// `disableAllHooks` where the organization, the person and the
    /// environment can set it, then Claude Code's own check of the file.
    private func claude() -> HookUse {
        if let moved = moved("CLAUDE_CONFIG_DIR", from: home + "/.claude") { return .off(moved) }
        for name in Self.claudeBareVariables where Self.isOn(environment[name]) { return .off(.variable(name)) }
        let managed = claudeManagedSettings()
        for name in ["disableAllHooks", "allowManagedHooksOnly"] {
            if let setting = managed[name], setting.on { return .off(.organization(name, file: setting.file)) }
        }
        let path = home + "/.claude/settings.json"
        let file = tilde(path)
        let settings = json(path)
        if managed["disableAllHooks"] == nil, settings?["disableAllHooks"]?.bool == true {
            return .off(.setting("disableAllHooks", file: file))
        }
        for name in Self.claudeBareVariables + ["CLAUDE_CONFIG_DIR"] {
            guard let value = settings?["env"]?[name]?.string, value.isEmpty == false else { continue }
            if name == "CLAUDE_CONFIG_DIR" || Self.isOn(value) { return .off(.setting("env.\(name)", file: file)) }
        }
        guard let claude = program("claude") else { return .cannotAsk }
        let run = ask(ProgramQuestion(argv: [claude, "doctor"]))
        guard let refusals = Self.claudeRefusals(run.stdout) else { return .noAnswer }
        guard let refusal = refusals.first(where: { $0.file == path && $0.keepsHooksOff }) else { return .on }
        return .off(.refused(file: file, why: refusal.words))
    }

    /// Variables that start Claude Code without the person's hooks.
    static let claudeBareVariables = ["CLAUDE_CODE_SIMPLE", "CLAUDE_CODE_SAFE_MODE"]

    /// The two switches in the organization's files. A later file wins:
    /// `managed-settings.json`, then `managed-settings.d` by name.
    private func claudeManagedSettings() -> [String: (on: Bool, file: String)] {
        let extra = claudeManaged + "/managed-settings.d"
        let files = [claudeManaged + "/managed-settings.json"]
            + names(extra).filter { $0.hasSuffix(".json") }.sorted().map { extra + "/" + $0 }
        var found: [String: (on: Bool, file: String)] = [:]
        for file in files {
            guard let settings = json(file) else { continue }
            for name in ["disableAllHooks", "allowManagedHooksOnly"] {
                if let on = settings[name]?.bool { found[name] = (on, file) }
            }
        }
        return found
    }

    /// One line `claude doctor` prints under "Invalid settings".
    struct ClaudeRefusal: Equatable, Sendable {
        var file: String
        /// `hooks.PreToolUse.8`; nil when it is about the whole file.
        var key: String?
        var why: String

        /// Whether Claude Code drops rv's hook over it. It keeps the rest of
        /// a file only where it says it left out one entry ("ignored",
        /// "skipped", "removed"); any other refusal costs the whole file,
        /// and so does anything it says about `hooks` itself.
        var keepsHooksOff: Bool {
            if key == "hooks" || why.contains("nothing it sits in is applied") { return true }
            return ["ignored", "skipped", "removed"].contains { why.contains($0) } == false
        }

        /// The refusal's first sentence, short enough for one finding.
        var words: String {
            let short = why.components(separatedBy: " — ").first ?? why
            return AgentHookUse.clipped((key.map { "\($0): " } ?? "") + short)
        }
    }

    /// The refusals in `claude doctor`'s report; nil when `text` isn't one.
    static func claudeRefusals(_ text: String) -> [ClaudeRefusal]? {
        guard text.contains("Claude Code doctor") else { return nil }
        guard let section = text.range(of: "\nInvalid settings\n") else { return [] }
        let body = text[section.upperBound...]
        let end = body.range(of: "\n\n")?.lowerBound ?? body.endIndex
        return body[..<end].split(separator: "\n").compactMap { line in
            guard line.hasPrefix("- ") else { return nil }
            let line = String(line.dropFirst(2))
            let keyed = line.range(of: " › ")
            let rest = keyed.map { String(line[$0.upperBound...]) } ?? line
            guard let colon = rest.range(of: ": ") else { return nil }
            let name = String(rest[..<colon.lowerBound])
            return ClaudeRefusal(
                file: keyed.map { String(line[..<$0.lowerBound]) } ?? name, key: keyed == nil ? nil : name,
                why: String(rest[colon.upperBound...]))
        }
    }

    /// The project folders whose own settings switch Claude Code's hooks
    /// off: the current one, and the ones under HOME that Claude Code knows.
    /// A folder's `settings.local.json` wins over its `settings.json`.
    func claudeFoldersWithoutHooks(current: String?) -> [(folder: String, file: String)] {
        guard claudeManagedSettings()["disableAllHooks"] == nil else { return [] }
        var folders: [String] = current.map(withParents) ?? []
        if case .object(let projects)? = json(home + "/.claude.json")?["projects"] {
            folders += projects.keys.sorted().filter { $0.hasPrefix(home + "/") }.prefix(500)
        }
        var seen: Set<String> = [home]
        return folders.filter { seen.insert($0).inserted }.compactMap { folder in
            let local = json(folder + "/.claude/settings.local.json")?["disableAllHooks"]?.bool
            if local == true { return (tilde(folder), ".claude/settings.local.json") }
            guard local == nil, json(folder + "/.claude/settings.json")?["disableAllHooks"]?.bool == true else { return nil }
            return (tilde(folder), ".claude/settings.json")
        }
    }

    /// `folder` and the folders above it, up to HOME: a repository's own
    /// settings also count when Claude Code is started below its root.
    private func withParents(_ folder: String) -> [String] {
        guard folder.hasPrefix(home + "/") else { return [folder] }
        var folders: [String] = []
        var next = folder
        while next.hasPrefix(home + "/") {
            folders.append(next)
            next = (next as NSString).deletingLastPathComponent
        }
        return folders
    }

    // MARK: - Codex

    /// Codex's own list of hooks. It names each hook's trust, and it holds
    /// none while hooks are switched off.
    private func codex() -> HookUse {
        if let moved = moved("CODEX_HOME", from: home + "/.codex") { return .off(moved) }
        guard let codex = program("codex") else { return .cannotAsk }
        let folders = JSONValue.array([.string(home)])
        let calls: [JSONValue] = [
            .object([
                "id": .number(0), "method": .string("initialize"),
                "params": .object(["clientInfo": .object(["name": .string("rv"), "version": .string("1")])]),
            ]),
            .object(["method": .string("initialized")]),
            .object(["id": .number(1), "method": .string("hooks/list"), "params": .object(["cwds": folders])]),
        ]
        let input = calls.compactMap { try? JSONEncoder().encode($0) }.map { String(decoding: $0, as: UTF8.self) + "\n" }
        let run = ask(ProgramQuestion(
            argv: [codex, "app-server"], input: input.joined(), answered: { Self.codexAnswer($0) != nil }))
        guard let answer = Self.codexAnswer(run.stdout) else { return .noAnswer }
        return Self.codexUse(answer, adapter: home + "/.codex/hooks/rv-guard.py")
    }

    /// The message that answers `hooks/list` (id 1).
    static func codexAnswer(_ text: String) -> JSONValue? {
        text.split(separator: "\n").lazy
            .compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
            .first { $0["id"]?.int == 1 && ($0["result"] != nil || $0["error"] != nil) }
    }

    /// What Codex's list says about the hooks that call `adapter`.
    static func codexUse(_ answer: JSONValue, adapter: String) -> HookUse {
        // A Codex from before hook trust has no `hooks/list` to ask.
        guard let result = answer["result"] else { return .cannotAsk }
        let folders = items(result["data"])
        let hooks = folders.flatMap { items($0["hooks"]) }.filter {
            $0["eventName"]?.string == "preToolUse" && $0["command"]?.string?.contains(adapter) == true
        }
        guard hooks.isEmpty == false else {
            if let error = folders.flatMap({ items($0["errors"]) }).first {
                return .off(.refused(file: "~/.codex/config.toml", why: clipped(error["message"]?.string ?? "it can't be read")))
            }
            let warnings = folders.flatMap { items($0["warnings"]) }.compactMap(\.string)
            if let broken = warnings.first(where: { $0.contains("hooks config") }) {
                return .off(.refused(file: "~/.codex/hooks.json", why: clipped(broken)))
            }
            return .off(.notListed)
        }
        if hooks.contains(where: { $0["enabled"]?.bool == false }) { return .off(.switchedOff) }
        let trust = Set(hooks.map { $0["trustStatus"]?.string ?? "" })
        if trust.contains("modified") { return .off(.untrusted(changed: true)) }
        if trust.contains("untrusted") { return .off(.untrusted(changed: false)) }
        return trust.isSubset(of: ["trusted", "managed"]) ? .on : .noAnswer
    }

    // MARK: - Hermes

    /// `hermes plugins list`: a new plugin is "not enabled" until it is
    /// turned on.
    private func hermes() -> HookUse {
        if let moved = moved("HERMES_HOME", from: home + "/.hermes") { return .off(moved) }
        guard let hermes = program("hermes") else { return .cannotAsk }
        return Self.hermesUse(ask(ProgramQuestion(argv: [hermes, "plugins", "list", "--user", "--json"])))
    }

    static func hermesUse(_ run: HookProver.Run) -> HookUse {
        // Its own warning. Every command of Hermes that writes this file now
        // would replace all of it with defaults, so rv must not run one.
        if run.stderr.contains("Failed to parse"), run.stderr.contains("config.yaml") {
            return .off(.refused(file: "~/.hermes/config.yaml", why: "it isn't valid YAML"))
        }
        guard let start = run.stdout.firstIndex(of: "["), let end = run.stdout.lastIndex(of: "]"), start < end,
              case .array(let plugins)? = try? JSONDecoder().decode(
                  JSONValue.self, from: Data(run.stdout[start...end].utf8))
        else { return .noAnswer }
        guard let rv = plugins.first(where: { $0["name"]?.string == "rv-guard" }) else { return .off(.notListed) }
        return rv["status"]?.string == "enabled" ? .on : .off(.pluginOff)
    }

    // MARK: - OpenClaw

    /// OpenClaw's settings file. Its own list says "enabled" for a plugin
    /// that the settings do not turn on and the agent never loads.
    private func openClaw() -> HookUse {
        for name in ["OPENCLAW_STATE_DIR", "OPENCLAW_HOME", "OPENCLAW_CONFIG_PATH", "OPENCLAW_PROFILE"] {
            let place = name == "OPENCLAW_HOME" ? home : home + "/.openclaw" + (name == "OPENCLAW_CONFIG_PATH" ? "/openclaw.json" : "")
            if let moved = moved(name, from: place) { return .off(moved) }
        }
        let path = home + "/.openclaw/openclaw.json"
        guard let data = read(path) else { return .off(.pluginOff) }
        let decoder = JSONDecoder()
        decoder.allowsJSON5 = true
        guard let settings = try? decoder.decode(JSONValue.self, from: data) else {
            return .off(.refused(file: tilde(path), why: "it isn't valid JSON5"))
        }
        return Self.openClawUse(settings, file: tilde(path))
    }

    static func openClawUse(_ settings: JSONValue, file: String) -> HookUse {
        let plugins = settings["plugins"]
        if plugins?["enabled"]?.bool == false { return .off(.setting("plugins.enabled", file: file)) }
        if items(plugins?["deny"]).contains(.string("rv-guard")) { return .off(.setting("plugins.deny", file: file)) }
        if plugins?["entries"]?["rv-guard"]?["enabled"]?.bool == true { return .on }
        // Another file adds to this one: what it says isn't read here.
        let included = [settings, plugins, plugins?["entries"]].contains { $0?["$include"] != nil }
        return included ? .noAnswer : .off(.pluginOff)
    }

    // MARK: - Shared

    /// The agent reads another folder than `place`, because `variable` says so.
    private func moved(_ variable: String, from place: String) -> HookOff? {
        guard let value = environment[variable]?.trimmingCharacters(in: .whitespaces), value.isEmpty == false,
              value != place, value != place + "/"
        else { return nil }
        return .otherFolder(variable: variable, folder: Self.clipped(tilde(value)))
    }

    /// Whether Claude Code reads a variable as switched on.
    static func isOn(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased() else { return false }
        return ["", "0", "false", "no", "off"].contains(value) == false
    }

    private func json(_ path: String) -> JSONValue? {
        read(path).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
    }

    private static func items(_ value: JSONValue?) -> [JSONValue] {
        guard case .array(let items)? = value else { return [] }
        return items
    }

    /// An agent's own words, safe to print and short enough for a finding.
    static func clipped(_ text: String) -> String {
        let shown = DisplayedText.field(text)
        return shown.count > 160 ? shown.prefix(159) + "…" : shown
    }

    private func tilde(_ path: String) -> String { SetupScreenWords.tilde(path, home: home) }
}

extension AgentHookUse {
    static func live(home: HomeDirectory, environment: [String: String]) -> AgentHookUse {
        #if os(macOS)
        let managed = "/Library/Application Support/ClaudeCode"
        #else
        let managed = "/etc/claude-code"
        #endif
        let offline = AgentProgram.offline(environment)
        return AgentHookUse(
            home: home.rawValue, environment: environment, claudeManaged: managed,
            read: { readRegularFile(URL(fileURLWithPath: $0)) },
            names: { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] },
            program: { AgentProgram.find($0, home: home.rawValue, environment: environment) },
            ask: { question in
                HookProver.ask(AgentProgram.neutral(question), environment: offline, deadline: .now + Self.patience)
            })
    }
}
