#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import enum RVDomain.PathText
import RVSecrets

/// The I/O around `BoxAgentLaunchPlan` for a launch: which agent it runs,
/// what the host says about the project and the user, and writing the box
/// home. The cage supervisor calls `narrowing` before its lease and
/// `stage` once the private home exists; the VM runner calls the same two
/// with the guest home it seeds.
public enum BoxAgentLaunchStaging {
    /// The agent a launch runs: the executable's name, or the first
    /// argument of `/usr/bin/env <name>` (how a VM box names a guest
    /// program). Nil for anything else.
    public static func agent(executable: String, arguments: [String]) -> BoxAgentLogin? {
        let name = PathText.lastComponent(executable)
        if name == "env", let first = arguments.first, first.hasPrefix("-") == false {
            return BoxAgentLogin(agentName: PathText.lastComponent(first))
        }
        return BoxAgentLogin(agentName: name)
    }

    /// The project's GitHub remote, from `<workspace>/.git/config`. A
    /// worktree (`.git` is a file) or a linked config gives nil: git in
    /// the box then has no token, which is the safe side.
    public static func remote(workspace: String) -> GitHubRemote? {
        BoxHomeStaging.readRegularFile("\(workspace)/.git/config", relative: ".git/config")
            .flatMap { BoxGitConfigText.origin(String(decoding: $0, as: UTF8.self)) }
    }

    /// The lease narrowing for a launch of `agent` in `workspace`.
    public static func narrowing(agent: BoxAgentLogin?, workspace: String) -> [String: URL] {
        guard agent != nil else { return [:] }
        return BoxAgentLaunchPlan.narrowing(remote: remote(workspace: workspace))
    }

    /// The user's git name and email from `~/.gitconfig`, else
    /// `~/.config/git/config`.
    static func identity(hostHome: String) -> (name: String?, email: String?) {
        for relative in [".gitconfig", ".config/git/config"] {
            guard let data = BoxHomeStaging.readRegularFile("\(hostHome)/\(relative)", relative: relative) else { continue }
            let found = BoxGitConfigText.identity(String(decoding: data, as: UTF8.self))
            if found.name != nil || found.email != nil { return found }
        }
        return (nil, nil)
    }

    /// The home directory in the passwd entry.
    static func passwdHome() -> String? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        let home = String(cString: directory)
        return home.hasPrefix("/") ? home : nil
    }

    /// Plans and writes the box home for a launch of `agent`, from the
    /// lease's environment (placeholders and base URLs only). Returns the
    /// plan so the caller can log its notes and left-out files; writes
    /// nothing when there is no host home to read from.
    @discardableResult
    public static func stage(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], boxHome: String, workspace: String,
        projectPathInBox: String?, hostHome: String? = nil, now: Date = Date()
    ) -> BoxAgentLaunchPlan? {
        stage(
            agent: agent, lease: lease, boxHome: boxHome, workspace: workspace, projectPathInBox: projectPathInBox,
            hostHome: hostHome, now: now, mcpBridge: nil)
    }

    static func stage(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], boxHome: String, workspace: String,
        projectPathInBox: String?, hostHome: String?, now: Date, mcpBridge: BoxMCPBridge.Endpoint?
    ) -> BoxAgentLaunchPlan? {
        guard let plan = launchPlan(
            agent: agent, lease: lease, workspace: workspace, projectPathInBox: projectPathInBox, hostHome: hostHome,
            now: now, mcpBridge: mcpBridge)
        else { return nil }
        BoxHomeStaging.write(plan.home, toHome: boxHome)
        return plan
    }

    /// The plan `stage` writes, from the lease's placeholders and the host
    /// home; nil when there is no host home to read from.
    static func launchPlan(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], workspace: String, projectPathInBox: String?,
        hostHome: String?, now: Date, githubAPISocket: String? = nil, mcpBridge: BoxMCPBridge.Endpoint? = nil,
        wall: String = "cage"
    ) -> BoxAgentLaunchPlan? {
        guard let hostHome = hostHome ?? passwdHome() else { return nil }
        // Only placeholders and gateway URLs: a profile's keychain entry
        // can carry a real value under the same name, and that must never
        // land in a box file.
        let environment = Dictionary(
            lease.filter { isPlaceholderOrGateway($0.value) }.map { ($0.name, $0.value) },
            uniquingKeysWith: { first, _ in first })
        let configDirectory = URL(fileURLWithPath: hostHome, isDirectory: true)
            .appendingPathComponent(".config", isDirectory: true).appendingPathComponent("rv", isDirectory: true)
        let account = CodexChatGPTLogin.storedAccount(configDirectory: configDirectory)
        var input = BoxAgentLaunchPlan.Input(
            agent: agent, login: BoxAgentHeldLogin.leased(agent, lease: environment, codexAccount: account),
            lease: environment, remote: remote(workspace: workspace), identity: identity(hostHome: hostHome),
            projectPathInBox: projectPathInBox, now: now, githubAPISocket: githubAPISocket)
        input.mcpBridge = mcpBridge
        input.wall = wall
        // Only the micro-VM shares rv's tools folder, where the review runs from.
        if agent == .claude, wall == "linux", BoxCodeReview.isOn(configDirectory: configDirectory) {
            input.review = BoxCodeReview.installScript(stateRoot: MicroVMHelper.stateRoot(home: hostHome))
        }
        if agent == .opencode {
            input.claudeAgent = BoxOpenCodeClaudeAgent.hasSharedLogin(stateRoot: MicroVMHelper.stateRoot(home: hostHome))
        }
        if agent == .pi {
            let routes = (try? ProviderCatalog.shipped.get()).map(PiProviders.routes(catalog:)) ?? []
            input.piStaged = BoxPiHome.staged(lease: environment, routes: routes)
            input.piPackage = BoxPiHome.packageSource()
        }
        return BoxAgentLaunchPlan.plan(input, source: BoxHomeStaging.liveSource(hostHome: hostHome))
    }
}

extension BoxAgentLaunchStaging {
    /// A gateway placeholder, the whole value (`<prefix>rvph_<32 hex>`, the
    /// prefix at most 32 of `A-Za-z0-9_-`), or rv's loopback gateway URL.
    /// A real value that merely contains `rvph_` is neither.
    static func isPlaceholderOrGateway(_ value: String) -> Bool {
        isPlaceholder(value) || value.hasPrefix("http://127.0.0.1:")
    }

    static func isPlaceholder(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        let found = SecretPlaceholder.occurrences(in: bytes)
        guard found.count == 1, let only = found.first,
            only.start + SecretPlaceholder.marker.count + SecretPlaceholder.tokenLength == bytes.count, only.start <= 32
        else { return false }
        return bytes[..<only.start].allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || $0 == 45 || $0 == 95
        }
    }
}

extension CodexChatGPTLogin {
    /// The account rv recorded at sign-in (`accountFile`), read as a
    /// regular file with no link followed; nil when there is none.
    public static func storedAccount(configDirectory: URL) -> Account? {
        BoxHomeStaging.readRegularFile(
            accountFile(configDirectory: configDirectory).path, relative: "logins/codex-account.json"
        ).flatMap(Account.init(encoded:))
    }
}

extension BoxAgentHeldLogin {
    /// The login a lease carries for `agent`: the secret whose placeholder
    /// it staged. Codex's ChatGPT sign-in wins over an API key, and needs
    /// the account rv recorded at sign-in.
    public static func leased(
        _ agent: BoxAgentLogin, lease: [String: String], codexAccount: CodexChatGPTLogin.Account?
    ) -> BoxAgentHeldLogin? {
        let candidates: [BoxAgentHeldLogin]
        switch agent {
        case .claude: candidates = []
        case .codex: candidates = (codexAccount.map { [.codexChatGPT($0)] } ?? []) + [.codexAPIKey]
        case .agy: candidates = [.geminiAPIKey]
        case .opencode:
            let chatGPT = lease[CodexChatGPTLogin.secretName] != nil ? codexAccount : nil
            return .openCode(chatGPT: chatGPT) { lease[$0] != nil }
        case .pi: candidates = []
        }
        return candidates.first { lease[$0.secretName] != nil }
    }
}
