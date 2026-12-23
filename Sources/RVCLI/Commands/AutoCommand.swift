import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVService
import RVTheme

/// `rv auto on|off`: the on-device judge, one word. `AutoRun` holds the logic.
struct AutoCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auto",
        abstract: "Let rv's on-device model also stop risky commands (off needs Touch ID)."
    )

    @Argument(help: "on or off. Without it, shows whether auto is on and what it stopped.")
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
            try CommandContext.failHomeMissing(command: "auto")
        }
        let json = format.json || format.robot
        let resolved = CeremonyCLI.appearance(json: json, robot: format.robot, plain: format.plain, noColor: format.noColor)
        let palette = resolved.appearance.palette
        let ink = Ink(palette)
        let world = AutoRun.World.live(env)
        switch state {
        case "on"?:
            var steps = InkSteps.stdout(palette: palette)
            throw ExitCode(await AutoRun.on(world, steps: &steps, json: json))
        case "off"?:
            // The owner check is the gate: an agent has no finger and does
            // not know the password, and without a terminal it is never asked.
            try CeremonyCLI.emit(await AutoRun.off(
                world, requester: .live(), ink: ink, json: json,
                authenticate: { summary in
                    #if canImport(LocalAuthentication)
                    CommandContext.writeStderr("  Touch ID to turn auto off …\n")
                    #endif
                    return try await CLIOwnerAuth.requireAuthenticated(reason: "Authenticate to \(summary).")
                }))
        default:
            try CeremonyCLI.emit(AutoRun.status(
                world, ink: ink, json: json, width: terminalColumns(isTerminal: CLIProcess.stdoutIsTTY())))
        }
    }
}

extension AutoRun.World {
    static func live(_ env: SetupEnvironment) -> AutoRun.World {
        let home = env.home
        #if os(macOS)
        let supported = FileManager.default.isExecutableFile(atPath: SetupRun.judgeExecutable(rvdPath: env.rvdPath))
        #else
        let supported = false
        #endif
        return AutoRun.World(
            home: home,
            supported: supported,
            health: { JudgeRuntime.bundleHealth(home: home, config: $0) },
            fetch: JudgeModelFetch(home: home),
            ask: AutoProbe.live(home: home),
            observing: ObserveRun.observing(env))
    }
}
