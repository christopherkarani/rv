import ArgumentParser
import Foundation
import RVTheme

/// `rv observe on|off`: rv checks everything and stops nothing, and logs
/// what it would have stopped. `ObserveRun` holds the logic.
struct ObserveCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "observe",
        abstract: "Let every command run and log what rv would stop (on needs Touch ID)."
    )

    @Argument(help: "on or off. Without it, shows whether rv is observing and the latest would-stops.")
    var state: String?

    @OptionGroup
    var format: FormatFlags

    func validate() throws {
        if let state, state != "on", state != "off" {
            throw ValidationError("expected on or off")
        }
    }

    func run() async throws {
        guard let env = SetupEnvironment.live() else {
            try CommandContext.failHomeMissing(command: "observe")
        }
        let json = format.json || format.robot
        switch state {
        case "off"?:
            try CeremonyCLI.emit(ObserveRun.off(env, json: json))
        case "on"?:
            // The owner check is the gate: an agent has no finger and does
            // not know the password, and without a terminal it is never asked.
            try CeremonyCLI.emit(await ObserveRun.on(
                env: env, requester: .live(), json: json,
                authenticate: { summary in
                    #if canImport(LocalAuthentication)
                    CommandContext.writeStderr("  Touch ID to observe …\n")
                    #endif
                    return try await CLIOwnerAuth.requireAuthenticated(reason: "Authenticate to \(summary).")
                }))
        default:
            let palette = CeremonyCLI.appearance(
                json: json, robot: format.robot, plain: format.plain, noColor: format.noColor).appearance.palette
            try CeremonyCLI.emit(ObserveRun.status(
                env, json: json, ink: Ink(palette), width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        }
    }
}
