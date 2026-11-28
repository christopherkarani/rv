import ArgumentParser
import Foundation
import RVDomain
import RVPolicy

/// What bare `rv` does (Q3, Chris). On a terminal a person is at, it opens
/// rv term (J3: rv term can act). Everyone else keeps what they got: a
/// pipe, a script or anything without a terminal gets the command list,
/// and a terminal under an agent (its markers in the environment), CI or
/// a dumb terminal gets the four-line status, which is also `rv status`.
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
        guard stdinIsTTY, stdoutIsTTY else { return .help }
        if AgentHostMarkers.callingHosts(in: environment).isEmpty == false { return .status }
        if let ci = environment["CI"], ci.isEmpty == false, ci != "0", ci != "false" { return .status }
        if environment["TERM"] == "dumb" { return .status }
        return .term
    }

    /// Runs bare `rv`.
    public static func run(stdinIsTTY: Bool, stdoutIsTTY: Bool, environment: [String: String]) async {
        switch route(stdinIsTTY: stdinIsTTY, stdoutIsTTY: stdoutIsTTY, environment: environment) {
        case .help:
            _ = HelpDispatch.tryEmit(arguments: [])
        case .status:
            await BareStatus.run()
        case .term:
            await RV.main([CommandVocabulary.Command.term.rawValue])
        }
    }
}

/// `rv status`: the four lines bare `rv` printed before it opened rv term.
struct StatusSummary: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: CommandVocabulary.Command.status.rawValue,
        abstract: "Am I safe? Who rv covers, today, the last stop, in four lines."
    )

    func run() async throws {
        await BareStatus.run()
    }
}
