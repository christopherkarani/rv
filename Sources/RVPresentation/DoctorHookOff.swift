import RVDomain

/// Why an agent never asks rv although rv's hook is in place: its own
/// settings keep the hook from running (`AgentHookUse`). Files are written
/// the way a person types them (`~/.claude/settings.json`).
public enum HookOff: Equatable, Sendable {
    /// A setting in one of the agent's files: `disableAllHooks`.
    case setting(String, file: String)
    /// The same, in a file the person's organization manages.
    case organization(String, file: String)
    /// A variable in the environment starts the agent without hooks.
    case variable(String)
    /// A variable sends the agent to another settings folder than the one
    /// rv's hook is in.
    case otherFolder(variable: String, folder: String)
    /// The agent refuses the settings file, and rv's hook with it. `why` is
    /// the agent's own reason.
    case refused(file: String, why: String)
    /// Codex runs a hook only once the person trusts it. `changed`: they
    /// did, and the hook's line has changed since.
    case untrusted(changed: Bool)
    /// rv's hook is there, switched off by hand in the agent's own list.
    case switchedOff
    /// The agent's own list doesn't hold rv's hook.
    case notListed
    /// rv's plugin is installed and not turned on.
    case pluginOff

    /// What turns it on is one command of the agent's own, which `rv setup`
    /// and doctor's yes run.
    public var isPluginOff: Bool { self == .pluginOff }
}

/// The words for an agent that doesn't ask rv, one owner for doctor, setup
/// and the keeper.
public enum HookOffWords {
    /// `Codex isn't asking rv`.
    public static func what(_ host: HookHost) -> String { "\(host.agentName) isn't asking rv" }

    /// Why, in one sentence.
    public static func why(_ host: HookHost, _ off: HookOff) -> String {
        let agent = host.agentName
        switch off {
        case .setting(let name, let file):
            return "\(name) in \(file) keeps rv's hook off."
        case .organization(let name, let file):
            return "\(name) in \(file) keeps rv's hook off. Your organization manages that file."
        case .variable(let name):
            return "\(name) is set, and \(agent) starts without hooks then."
        case .otherFolder(let variable, let folder):
            return "\(variable) sends \(agent) to \(folder), and rv's hook isn't there."
        case .refused(let file, let why):
            return "\(agent) refuses \(file), and rv's hook with it: \(why)"
        case .untrusted(changed: false):
            return "\(agent) runs a hook only once you trust it, and you haven't trusted rv's yet."
        case .untrusted(changed: true):
            return "rv's hook changed since you trusted it, so \(agent) skips it until you trust it again."
        case .switchedOff:
            return "rv's hook is switched off in \(agent)'s own list."
        case .notListed:
            return isPlugin(host)
                ? "\(agent) doesn't list rv's plugin."
                : "\(agent) lists no hook of rv's: its hooks are switched off."
        case .pluginOff:
            return "rv's plugin is installed, and \(agent) keeps a new plugin off until it is turned on."
        }
    }

    /// What gets rv asked again: a command to copy, or words.
    public static func fix(_ host: HookHost, _ off: HookOff) -> String {
        let agent = host.agentName
        switch off {
        case .setting(let name, let file): return "take \(name) out of \(file)"
        case .organization: return "ask whoever manages that file to let rv's hook run"
        case .variable(let name), .otherFolder(let name, _): return "start \(agent) without \(name)"
        case .refused(let file, _): return host == .claude ? "fix it, then check with: claude doctor" : "repair \(file)"
        case .untrusted: return "in \(agent), type /hooks and trust rv"
        case .switchedOff: return "in \(agent), type /hooks and switch rv's hook on"
        case .notListed:
            return isPlugin(host) ? "rv setup" : "in ~/.codex/config.toml, under [features], set hooks = true"
        case .pluginOff: return turnOnCommand(host)
        }
    }

    /// Whether `fix` is a command to copy.
    public static func fixIsCommand(_ host: HookHost, _ off: HookOff) -> Bool {
        switch off {
        case .pluginOff: return true
        case .notListed: return isPlugin(host)
        case .setting, .organization, .variable, .otherFolder, .refused, .untrusted, .switchedOff: return false
        }
    }

    /// The agent's own command that turns rv's plugin on.
    public static func turnOnCommand(_ host: HookHost) -> String {
        "\(host == .openclaw ? "openclaw" : "hermes") plugins enable rv-guard"
    }

    /// The one line setup ends with: `Codex asks once: in Codex, type
    /// /hooks and trust rv`.
    public static func closingLine(_ host: HookHost, _ off: HookOff) -> String {
        switch off {
        case .untrusted(changed: false): return "\(host.agentName) asks once: \(fix(host, off))"
        case .untrusted(changed: true): return "\(host.agentName) asks again: \(fix(host, off))"
        default: return "\(what(host)): \(fix(host, off))"
        }
    }

    /// What `rv doctor --details` and `--json` say doctor looked at.
    static func looked(_ host: HookHost) -> String {
        switch host {
        case .claude: "Claude Code's settings files and claude doctor"
        case .codex: "Codex's own list of hooks (codex app-server, hooks/list)"
        case .hermes: "hermes plugins list"
        case .openclaw: "~/.openclaw/openclaw.json"
        case .grok, .pi, .opencode, .cursor, .antigravity, .muse: "its settings"
        }
    }

    static func isPlugin(_ host: HookHost) -> Bool { host == .hermes || host == .openclaw }
}

extension DoctorMoreCheck {
    /// The finding for an agent whose own settings keep rv's hook off.
    public static func hookOff(_ host: HookHost, _ off: HookOff) -> DoctorMoreCheck {
        DoctorMoreCheck(
            id: hookOffID(host), row: .agents, severity: .fail, what: HookOffWords.what(host),
            body: BoxHelperWords.wrap(HookOffWords.why(host, off), width: 68),
            detail: "\(HookOffWords.why(host, off)) Looked at: \(HookOffWords.looked(host))",
            fix: HookOffWords.fix(host, off), fixIsCommand: HookOffWords.fixIsCommand(host, off),
            tier: off.isPluginOff ? .oneYes : .you, action: off.isPluginOff ? .turnOnPlugin(host) : nil)
    }

    public static func hookOffID(_ host: HookHost) -> String { "hook-not-asked-\(host.rawValue)" }

    /// The finding for an agent that is installed and gave no answer rv can
    /// read: rv's hook is in place, and nothing says it is used.
    public static func hookUnknown(_ host: HookHost) -> DoctorMoreCheck {
        let agent = host.agentName
        let see: (words: String, fix: String, isCommand: Bool) = switch host {
        case .claude: ("Only a newer Claude Code can tell. Update it, then run rv doctor again:", "claude update", true)
        case .hermes: ("See for yourself:", "hermes plugins list", true)
        case .openclaw: ("Its settings include another file, which rv doesn't read. See for yourself:", "openclaw config get plugins", true)
        default: ("See for yourself:", "in \(agent), type /hooks", false)
        }
        return DoctorMoreCheck(
            id: "hook-unknown-\(host.rawValue)", row: .agents, severity: .warn,
            what: "\(agent) didn't say whether it runs rv's hook", body: [see.words],
            detail: "Asked: \(HookOffWords.looked(host)). No answer rv can read",
            fix: see.fix, fixIsCommand: see.isCommand, tier: .info)
    }

    /// One finding for the project folders whose own settings switch
    /// Claude Code's hooks off there.
    public static func hookOffFolders(_ folders: [(folder: String, file: String)]) -> DoctorMoreCheck? {
        guard let first = folders.first else { return nil }
        let count = folders.count == 1 ? "1 folder" : "\(folders.count) folders"
        let shown = folders.prefix(5).map { "\($0.folder): disableAllHooks in \($0.file)" }
        return DoctorMoreCheck(
            id: "hook-off-folder", row: .agents, severity: .fail,
            what: "\(HookOffWords.what(.claude)) in \(count)",
            body: shown + (folders.count > 5 ? ["and \(folders.count - 5) more"] : []),
            detail: "disableAllHooks in the settings of \(count): " + folders.map(\.folder).joined(separator: ", "),
            fix: folders.count == 1 ? "take disableAllHooks out of \(first.folder)/\(first.file)" : "take disableAllHooks out of each",
            tier: .you)
    }
}
