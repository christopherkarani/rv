import RVDomain
import RVPolicy

struct OwnedHostAdapterPath: Equatable, Sendable {
    var host: HookHost
    var detectionDirectory: String
    var executableName: String
    var destination: String
}

struct OwnedPaths: Equatable, Sendable {
    var home: HomeDirectory

    var configDirectory: String { home.rawValue + "/.config/rv" }
    /// `RVDStateMarker`: whether rvd ran here and whether a restart is due.
    var rvdStateMarker: String { home.rawValue + "/.config/rv/rvd-state" }
    var grokDirectory: String { home.rawValue + "/.grok" }
    var grokHook: String { home.rawValue + "/.grok/hooks/rv.json" }
    var piDirectory: String { home.rawValue + "/.pi" }
    /// The rv package for Pi (`PiPackage`): index.ts, package.json, rv-context.json.
    var piPackageDirectory: String { home.rawValue + "/" + PiPackage.directoryComponents.joined(separator: "/") }
    var piExtension: String { piPackageDirectory + "/" + PiPackage.indexFileName }
    var piPackageManifest: String { piPackageDirectory + "/" + PiPackage.manifestFileName }
    var piPackageContext: String { piPackageDirectory + "/" + PiPackage.contextFileName }
    /// The single-file guard rv wrote before the package; setup retires it.
    var piLegacyGuard: String { home.rawValue + "/" + PiPackage.legacyGuardComponents.joined(separator: "/") }
    var openCodeDirectory: String { home.rawValue + "/.config/opencode" }
    var openCodePlugin: String { home.rawValue + "/.config/opencode/plugins/rv-guard.js" }
    var openCodeTuiPlugin: String { home.rawValue + "/.config/opencode/plugins/rv-guard-tui.js" }
    var openCodeTuiAskPackage: String { home.rawValue + "/.config/opencode/rv-guard-tui-ask" }
    var openCodeConfig: String { home.rawValue + "/.config/opencode/opencode.json" }
    var claudeDirectory: String { home.rawValue + "/.claude" }
    var claudeSettings: String { home.rawValue + "/.claude/settings.json" }
    var openClawDirectory: String { home.rawValue + "/.openclaw" }
    var openClawPlugin: String { home.rawValue + "/.openclaw/extensions/rv-guard/index.js" }
    var openClawConfig: String { home.rawValue + "/.openclaw/openclaw.json" }
    var hermesDirectory: String { home.rawValue + "/.hermes" }
    var hermesPlugin: String { home.rawValue + "/.hermes/plugins/rv-guard/__init__.py" }
    var hermesConfig: String { home.rawValue + "/.hermes/config.yaml" }
    var codexDirectory: String { home.rawValue + "/.codex" }
    var codexHook: String { home.rawValue + "/.codex/hooks/rv-guard.py" }
    var codexHooksJSON: String { home.rawValue + "/.codex/hooks.json" }
    var codexConfig: String { home.rawValue + "/.codex/config.toml" }
    var cursorDirectory: String { home.rawValue + "/.cursor" }
    var cursorHook: String { home.rawValue + "/.cursor/hooks/rv-guard.py" }
    var cursorHooksJSON: String { home.rawValue + "/.cursor/hooks.json" }
    var antigravityDirectory: String { home.rawValue + "/.gemini/antigravity-cli" }
    var antigravityHooksJSON: String { home.rawValue + "/.gemini/config/hooks.json" }
    var museDirectory: String { home.rawValue + "/.config/muse" }
    var museSettings: String { home.rawValue + "/.config/muse/settings.json" }
    var museHooks: String { home.rawValue + "/.config/muse/rv-hooks.json" }
    /// User skill directories that load a `rv/SKILL.md` (`AgentSkill`).
    /// Codex reads the shared `~/.agents/skills`; OpenCode also reads the
    /// Claude and `.agents` folders, so the same rv-owned text may load twice.
    var claudeAgentSkill: String { home.rawValue + "/.claude/skills/rv/SKILL.md" }
    var codexAgentSkill: String { home.rawValue + "/.agents/skills/rv/SKILL.md" }
    var openCodeAgentSkill: String { home.rawValue + "/.config/opencode/skills/rv/SKILL.md" }
    var launchAgent: String { home.rawValue + "/Library/LaunchAgents/dev.rv.evaluate.plist" }
    var custodianLaunchAgent: String { home.rawValue + "/Library/LaunchAgents/dev.rv.mcp-custodian.plist" }
    var judgeLaunchAgent: String { home.rawValue + "/Library/LaunchAgents/dev.rv.judge.plist" }
    /// Written by `rv audit forward --install` (`AuditForwardInstall.label`).
    var auditForwardLaunchAgent: String { home.rawValue + "/Library/LaunchAgents/dev.rv.audit-forward.plist" }
    var auditForwardTimer: String { home.rawValue + "/.config/systemd/user/" + AuditForwardInstall.timerUnit }
    var auditForwardUnits: [String] {
        [auditForwardTimer, home.rawValue + "/.config/systemd/user/" + AuditForwardInstall.serviceUnit]
    }
    var custodianAppExecutable: String {
        home.rawValue + "/Applications/RVApprovals.app/Contents/MacOS/rv-mcp-custodian"
    }
    var systemdUserUnit: String { home.rawValue + "/.config/systemd/user/dev.rv.evaluate.service" }
    /// The file that registers rvd with this platform's supervisor: the
    /// systemd user unit on Linux, the LaunchAgent plist elsewhere.
    var evaluateServiceFile: String {
#if os(Linux)
        systemdUserUnit
#else
        launchAgent
#endif
    }
    var localRv: String { home.rawValue + "/.local/bin/rv" }
    var localRvCli: String { home.rawValue + "/.local/bin/rv-cli" }
    var localRvd: String { home.rawValue + "/.local/bin/rvd" }
    var localWorkspaceHost: String { home.rawValue + "/.local/bin/rv-workspace-host" }
    /// install.sh's bin dir; `InstallManifest` names what rv owns in it.
    var localBinDirectory: String { home.rawValue + "/.local/bin" }
    /// The approvals custodian bundle install.sh copies on macOS.
    var approvalsApp: String { home.rawValue + "/Applications/RVApprovals.app" }
    /// Judge weights install.sh downloads (hundreds of MB). `rv uninstall`
    /// keeps them unless asked (`--remove-models`).
    var modelsDirectory: String { home.rawValue + "/.config/rv/models" }

    /// The rv agent skill a host loads, or nil for a host with no
    /// documented user skill directory.
    func agentSkill(for host: HookHost) -> String? {
        switch host {
        case .claude: claudeAgentSkill
        case .codex: codexAgentSkill
        case .opencode: openCodeAgentSkill
        case .grok, .pi, .openclaw, .hermes, .cursor, .antigravity, .muse: nil
        }
    }

    var hostAdapters: [OwnedHostAdapterPath] {
        HookHost.setupSlotOrder.map(hostAdapter)
    }

    func hostAdapter(for host: HookHost) -> OwnedHostAdapterPath {
        switch host {
        case .grok:
            OwnedHostAdapterPath(
                host: .grok,
                detectionDirectory: grokDirectory,
                executableName: "grok",
                destination: grokHook
            )
        case .pi:
            OwnedHostAdapterPath(
                host: .pi,
                detectionDirectory: piDirectory,
                executableName: "pi",
                destination: piExtension
            )
        case .opencode:
            OwnedHostAdapterPath(
                host: .opencode,
                detectionDirectory: openCodeDirectory,
                executableName: "opencode",
                destination: openCodePlugin
            )
        case .claude:
            OwnedHostAdapterPath(
                host: .claude,
                detectionDirectory: claudeDirectory,
                executableName: "claude",
                destination: claudeSettings
            )
        case .openclaw:
            OwnedHostAdapterPath(
                host: .openclaw,
                detectionDirectory: openClawDirectory,
                executableName: "openclaw",
                destination: openClawPlugin
            )
        case .hermes:
            OwnedHostAdapterPath(
                host: .hermes,
                detectionDirectory: hermesDirectory,
                executableName: "hermes",
                destination: hermesPlugin
            )
        case .codex:
            OwnedHostAdapterPath(
                host: .codex,
                detectionDirectory: codexDirectory,
                executableName: "codex",
                destination: codexHook
            )
        case .cursor:
            OwnedHostAdapterPath(
                host: .cursor,
                detectionDirectory: cursorDirectory,
                executableName: "cursor",
                destination: cursorHook
            )
        case .antigravity:
            OwnedHostAdapterPath(
                host: .antigravity,
                detectionDirectory: antigravityDirectory,
                executableName: "agy",
                destination: antigravityHooksJSON
            )
        case .muse:
            OwnedHostAdapterPath(
                host: .muse,
                detectionDirectory: museDirectory,
                executableName: "muse",
                destination: museHooks
            )
        }
    }
}
