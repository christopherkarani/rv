#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The agent a launch runs in the Mac cage; nil for a VM launch or any
/// other program.
func cagedAgent(_ request: IsolatedLaunchRequest) -> BoxAgentLogin? {
    guard request.microVMProfile == nil else { return nil }
    return BoxAgentLaunchStaging.agent(executable: request.command.executable, arguments: request.command.arguments)
}

/// The Mac cage's half of a launch's keys (Chris, 22 Dec 2026: the cage
/// gets what the micro-VM gets). The keys themselves are in the agent's
/// environment as stand-ins; here is how it asks for one it lacks, and how
/// one that is added later reaches it.
///
/// The one thing the VM has and the cage does not: a library that ignores
/// the address rv sets (Stripe's, Twilio's) talks to the site itself, where
/// a stand-in is refused. The VM answers for those sites; the cage shares
/// the Mac's network and cannot.
extension BoxAgentLaunchStaging {
    /// In the cage's home: what `BoxKeyDesk` writes a late key into.
    static let cageKeysFolder = ".rv-keys"

    /// `stage`, with `keys` offered as an MCP server. Returns the
    /// environment entries that make new shells read a late key.
    static func stageCage(
        agent: BoxAgentLogin, lease: [(name: String, value: String)], boxHome: String, workspace: String,
        keys: BoxKeyDesk?, hostHome: String? = nil, now: Date = Date()
    ) -> [String] {
        let hostHome = hostHome ?? passwdHome()
        let bridge = keys.flatMap { keys in
            hostHome.flatMap { BoxMCPBridge.ensure(desk: keys, project: workspace, hostHome: $0, agent: agent) }
        }
        let plan = stage(
            agent: agent, lease: lease, boxHome: boxHome, workspace: workspace, projectPathInBox: workspace,
            hostHome: hostHome, now: now, mcpBridge: bridge)
        guard let keys, plan != nil else { return [] }
        let folder = "\(boxHome)/\(cageKeysFolder)"
        guard mkdir(folder, 0o700) == 0 else { return [] }
        keys.staged(in: folder, answersSites: false)
        // bash reads `BASH_ENV`; zsh, the Mac's own shell, `~/.zshenv`.
        let arrivals = "\(folder)/\(BoxKeyDesk.arrivalsFile)"
        let word = BoxKeyDesk.quoted(arrivals)
        BoxHomeStaging.append("[ -r \(word) ] && . \(word)\n", to: "\(boxHome)/.zshenv")
        return ["BASH_ENV=\(arrivals)"]
    }
}

extension BoxHomeStaging {
    /// Adds `text` to rv's own file in a new box home, before the agent
    /// runs; made when missing, and no link is followed.
    static func append(_ text: String, to path: String) {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { return }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try? file.write(contentsOf: Data(text.utf8))
    }
}
