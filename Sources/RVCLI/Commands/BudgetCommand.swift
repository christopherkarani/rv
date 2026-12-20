import ArgumentParser
import Foundation
import RVDomain
import RVService
import RVTheme

/// `rv budget`: today's spend, and one daily line. `BudgetRun` holds the logic.
struct BudgetCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "budget",
        abstract: "See what your agents spent today, and draw a daily line (raises need Touch ID)."
    )

    @Argument(parsing: .allUnrecognized, help: "20 a day, +10 today, or off. Without it, shows today.")
    var words: [String] = []

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        guard let env = SetupEnvironment.live() else {
            try CommandContext.failHomeMissing(command: "budget")
        }
        let change: BudgetRun.Change?
        switch BudgetRun.parse(words) {
        case .success(let parsed): change = parsed
        case .failure(let failure):
            CommandContext.writeStderr(BudgetRun.parseMessage(failure))
            throw ExitCode(64)
        }
        let json = format.json || format.robot
        let resolved = CeremonyCLI.appearance(json: json, robot: format.robot, plain: format.plain, noColor: format.noColor)
        let ink = Ink(resolved.appearance.palette)
        let world = BudgetRun.World.live(home: env.home)
        guard let change else {
            try CeremonyCLI.emit(BudgetRun.view(
                world, ink: ink, json: json, width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
            return
        }
        // The owner check is the gate for anything that lets more run.
        try CeremonyCLI.emit(await BudgetRun.change(
            change, world: world, requester: .live(), ink: ink, json: json,
            authenticate: { summary in
                #if canImport(LocalAuthentication)
                CommandContext.writeStderr("  Touch ID to \(summary) …\n")
                #endif
                return try await CLIOwnerAuth.requireAuthenticated(reason: "Authenticate to \(summary).")
            }))
    }
}
