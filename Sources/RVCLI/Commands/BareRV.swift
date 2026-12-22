import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// What bare `rv` does (Q3, Chris). On a terminal a person is at, it opens
/// rv term (J3: rv term can act). Everyone else (a pipe, a script, a
/// terminal under an agent, CI, a dumb terminal) gets the status lines,
/// which are also `rv status` (the one look, 2026-12-20).
public enum BareRV {
    public enum Route: Equatable, Sendable {
        /// `rv --help`'s page.
        case help
        /// The four lines (C4).
        case status
        /// `rv term`.
        case term
    }

    public static func route(stdinIsTTY: Bool, stdoutIsTTY: Bool, environment: [String: String]) -> Route {
        // Off a terminal (a pipe, a script, an agent) bare rv prints the
        // status lines, the same words a person sees (the one look).
        guard stdinIsTTY, stdoutIsTTY else { return .status }
        if AgentHostMarkers.underAnAgent(in: environment) { return .status }
        if let ci = environment["CI"], ci.isEmpty == false, ci != "0", ci != "false" { return .status }
        if environment["TERM"] == "dumb" { return .status }
        return .term
    }

    /// Runs bare `rv`.
    public static func run(stdinIsTTY: Bool, stdoutIsTTY: Bool, environment: [String: String]) async {
        let route = route(stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, environment: environment)
        if route != .help {
            showAgentWatchChanges()
        }
        switch route {
        case .help:
            _ = HelpDispatch.tryEmit(arguments: [])
        case .status:
            await BareStatus.run()
        case .term:
            await RV.main([CommandVocabulary.Command.term.rawValue])
            #if os(macOS)
            // Boxes on now, and what rv ended while you were away, once rv
            // term gives the terminal back.
            if let home = CLIProcess.home() {
                let lines = BoxEnd.bareBlock(home: home, palette: BoxInk.palette(
                    isTerminal: isatty(STDOUT_FILENO) == 1, environment: CLIProcess.environment()))
                if lines.isEmpty == false { CommandContext.writeStdout(lines.joined(separator: "\n") + "\n") }
            }
            #endif
        }
    }
}

extension BareRV {
    /// What the agent watch changed since a person last looked
    /// (`✓ Now guarding Antigravity`), shown once.
    static func showAgentWatchChanges() {
        guard let home = CLIProcess.home() else { return }
        let layout = OwnedPaths(home: home)
        let changes = AgentWatch.Note.take(layout: layout, files: FileOps(fileManager: .default))
        guard changes.isEmpty == false else { return }
        let ink = Ink(BoxInk.palette(isTerminal: isatty(STDOUT_FILENO) == 1, environment: CLIProcess.environment()))
        CommandContext.writeStdout(changes.map { ink.doneLine($0) + "\n" }.joined())
    }
}

/// `rv status`: the four lines bare `rv` printed before it opened rv term.
struct StatusSummary: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.status.rawValue,
        abstract: "Am I safe? Who rv covers, today, the last stop, in four lines."
    )

    @Flag(name: .long, help: "The same facts as JSON, with the next step.")
    var json = false

    func run() async throws {
        await BareStatus.run(json: json)
    }
}
