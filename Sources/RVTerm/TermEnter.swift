/// `e`: reopen a finished run's conversation. rv term hands the terminal
/// to `rv <agent>` with the agent's own "continue" words, in the run's
/// folder, and takes the screen back when the agent exits.
public struct TermEnterRequest: Equatable, Sendable {
    public var run: String
    public var agent: String
    public var project: String
    /// After `rv <agent>`: ["--continue"], ["resume", "--last"].
    public var arguments: [String]

    public init(run: String, agent: String, project: String, arguments: [String]) {
        self.run = run
        self.agent = agent
        self.project = project
        self.arguments = arguments
    }

    /// The command as the person would type it.
    public var command: String {
        (["cd", project, "&&", "rv", agent] + arguments).joined(separator: " ")
    }
}

public enum TermEnter {
    /// The agents `rv <agent>` starts in a box, in the order `n` lists them.
    public static let agents = ["claude", "codex", "agy", "pi", "opencode"]

    /// The words each agent's own CLI uses to pick up its newest
    /// conversation in a folder; nil for an agent rv can't reopen yet.
    public static func arguments(for agent: String) -> [String]? {
        switch agent {
        case "claude": ["--continue"]
        case "codex": ["resume", "--last"]
        case "pi", "opencode": ["--continue"]
        default: nil
        }
    }
}

extension TermState {
    /// `e` on a run. A run still going belongs to the terminal that started
    /// it until rv can hold an agent's screen; a finished one reopens here.
    mutating func enterAgent(_ run: TermRun) {
        let agent = run.facts.agent
        if run.isRunning {
            message = TermMessage(text: "\(agent) is running in the terminal that started it. Stepping in from rv term comes later.",
                                  at: now, hold: Self.instructionWindow)
            return
        }
        guard let arguments = TermEnter.arguments(for: agent) else {
            message = TermMessage(text: "rv term can't reopen \(agent)'s conversation yet. Start a new one:",
                                  command: "cd \(run.facts.project) && rv \(agent)", at: now, hold: Self.instructionWindow)
            return
        }
        let request = TermEnterRequest(run: run.id, agent: agent, project: run.facts.project, arguments: arguments)
        if canAnswer {
            enterRequest = request
        } else {
            message = TermMessage(text: "Reopen it at your own terminal", command: request.command, at: now,
                                  hold: Self.instructionWindow)
        }
    }

    /// Where `n` starts an agent: the picked run's folder, else the folder
    /// rv term was started in.
    var newAgentFolder: String? {
        let run = shownRun ?? (navigation.current == .glance ? glanceRuns[safe: glanceRunIndex] : nil)
        return run?.facts.project ?? folder
    }

    /// `n` with an agent picked: hands the terminal to `rv <agent>` in
    /// that folder; off the owner's terminal, shows the command.
    mutating func startAgent(_ agent: String) {
        guard let project = newAgentFolder else {
            message = TermMessage(text: "Start an agent in its folder", command: "rv \(agent)", at: now, hold: Self.instructionWindow)
            return
        }
        let request = TermEnterRequest(run: "", agent: agent, project: project, arguments: [])
        if canAnswer {
            enterRequest = request
        } else {
            message = TermMessage(text: "Start it at your own terminal", command: request.command, at: now,
                                  hold: Self.instructionWindow)
        }
    }

    /// The reopen the command should run, once; nil afterwards.
    public mutating func takeEnter() -> TermEnterRequest? {
        defer { enterRequest = nil }
        return enterRequest
    }

    /// What came of a reopen.
    public mutating func finishEnter(ok: Bool, line: String) {
        message = TermMessage(text: (ok ? "✓ " : "✕ ") + line, at: now, hold: Self.instructionWindow)
    }
}
