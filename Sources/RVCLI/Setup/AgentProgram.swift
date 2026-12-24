import Foundation
import RVDomain
import RVMCP
import RVPresentation
import RVService

/// The agents' own programs, run by rv to ask them something or to turn
/// rv's plugin on.
enum AgentProgram {
    /// `name` on PATH, else where agents install themselves: launchd's PATH
    /// is shorter than the person's.
    static func find(_ name: String, home: String, environment: [String: String]) -> String? {
        let path = (environment["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        let usual = [home + "/.local/bin", home + "/.claude/local"]
            // A HOME that isn't the person's own (a test's) has only its PATH.
            + (LoginHome.matchesProcessHome(home) ? ["/opt/homebrew/bin", "/usr/local/bin"] : [])
        return (path + usual).lazy.map { $0 + "/" + name }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// The person's environment with every way out to the network behind a
    /// dead proxy: rv asks about this machine only.
    static func offline(_ environment: [String: String]) -> [String: String] {
        let nowhere = "http://127.0.0.1:9"
        var offline = environment
        for name in ["HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY"] {
            offline[name] = nowhere
            offline[name.lowercased()] = nowhere
        }
        offline["NO_PROXY"] = ""
        offline["no_proxy"] = ""
        offline["ANTHROPIC_BASE_URL"] = nowhere
        offline["NO_COLOR"] = "1"
        offline["TERM"] = "dumb"
        return offline
    }

    /// `question` from `/`, not from the person's folder: in a project they
    /// trust, `claude doctor` starts their shell to time it.
    static func neutral(_ question: ProgramQuestion) -> ProgramQuestion {
        var neutral = question
        neutral.argv = ["/bin/sh", "-c", "cd / && exec \"$@\"", "sh"] + question.argv
        return neutral
    }
}

/// rv's plugin in the agents that keep a new plugin off until it is turned
/// on, Hermes and OpenClaw. Their settings are YAML and JSON5 that a person
/// also writes, so each agent changes its own file, after a copy of it.
struct AgentPlugin {
    /// OpenClaw needs about 6 seconds.
    static let patience: Duration = .seconds(30)

    var environment: [String: String]
    var layout: OwnedPaths
    var files: FileOps

    /// Turns rv's plugin on in each of `hosts`, side by side. Whether it is
    /// on then is the agent's to say (`AgentHookUse`), so nothing returns.
    func turnOn(_ hosts: [HookHost]) {
        run(hosts.compactMap { host in
            switch host {
            case .hermes:
                Change(program: "hermes", words: ["plugins", "enable", "rv-guard", "--no-allow-tool-override"],
                       settings: layout.hermesConfig)
            case .openclaw:
                Change(program: "openclaw", words: ["plugins", "enable", "rv-guard"], settings: layout.openClawConfig)
            case .grok, .pi, .opencode, .claude, .codex, .cursor, .antigravity, .muse:
                nil
            }
        })
    }

    /// Takes rv's plugin out of the settings of the agents in `hosts` that
    /// mind: OpenClaw warns at every start about a plugin that is gone,
    /// Hermes passes over its name without a word.
    func forget(_ hosts: [HookHost]) {
        guard hosts.contains(.openclaw), let settings = files.readData(layout.openClawConfig),
              String(decoding: settings, as: UTF8.self).contains("rv-guard")
        else { return }
        run([Change(program: "openclaw", words: ["config", "unset", "plugins.entries.rv-guard"], settings: layout.openClawConfig)])
    }

    private struct Change {
        var program: String
        var words: [String]
        var settings: String
    }

    private func run(_ changes: [Change]) {
        let home = layout.home.rawValue
        let commands = changes.compactMap { change -> [String]? in
            guard let program = AgentProgram.find(change.program, home: home, environment: environment) else { return nil }
            do {
                // Compared with nothing, so any bytes there are kept.
                _ = try ConfigBackup.preserve(change.settings, before: Data(), fileManager: files.fileManager)
            } catch {
                return nil
            }
            return [program] + change.words
        }
        let offline = AgentProgram.offline(environment)
        let deadline = ContinuousClock.now + Self.patience
        DispatchQueue.concurrentPerform(iterations: commands.count) { index in
            _ = HookProver.ask(
                AgentProgram.neutral(ProgramQuestion(argv: commands[index])), environment: offline, deadline: deadline)
        }
    }
}
