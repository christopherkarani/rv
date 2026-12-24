import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVSecrets

/// `rv keys`: every key rv keeps, at a glance (`KeysGlance`).
struct Keys: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "keys",
        abstract: "Every key your agents use: where it goes, who used it last, what needs you.",
        subcommands: [KeysList.self, KeysRotate.self, KeysFind.self, KeysRemove.self, KeyClipboardWipe.self],
        defaultSubcommand: KeysList.self
    )
}

struct KeysList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "The keys rv keeps, the ones this project lists, or one key's page. Never shows a value."
    )

    @Argument(help: "A key to look at (stripe), then what to change: allow refunds, live, test.")
    var words: [String] = []

    @OptionGroup var format: FormatFlags

    func run() async throws { try await KeysWordsRun.run(words, format: format) }
}

struct KeysRotate: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "rotate",
        abstract: "Swap a key for a new one. Agents that are running keep going."
    )

    @Argument(help: "Whose key: stripe, or its name.") var name: String

    func run() async throws {
        let home = try CommandContext.requireHome(command: "keys rotate")
        let environment = CLIProcess.environment()
        let gate = KeysGate.decide(
            interactive: KeysTerminal.current().isInteractive(), agents: AgentHostMarkers.callingHosts(in: environment))
        if let refusal = KeepScreen.gate(gate) {
            CommandContext.writeStderr(refusal.replacingOccurrences(of: "rv keys add", with: "rv keys rotate"))
            throw ExitCode(OwnerConfirmation.refusalExitCode)
        }
        let code = await KeyAddRun.live(KeyAddRun.Request(word: name, rotate: true), home: home)
        if code != 0 { throw ExitCode(code) }
    }
}
