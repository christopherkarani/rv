import ArgumentParser
import Foundation
import RVPolicy
import RVPresentation
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

struct Doctor: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "doctor",
        abstract: "Check everything, and fix what it can."
    )

    @OptionGroup
    var format: FormatFlags

    @Flag(name: .long, help: "Every fact: each agent, the service, rules, settings and box leftovers.")
    var details = false

    func run() async throws {
        let ctx = CommandContext.current(command: "doctor", format: format)
        let collect = {
            await DoctorRun.collect(
                environment: { DoctorEnvironment.live() },
                client: ServiceClient.probing(home: ctx.home),
                appearance: ctx.appearance,
                details: details
            )
        }
        guard let outcome = await collect() else {
            try ctx.failHomeMissing()
        }
        // Second CLI cut: doctor fixes what it finds. At a terminal, and
        // never in an agent's run or CI, one question runs the repair
        // (`rv setup` or `rv service restart`), then doctor checks again.
        if let repair = outcome.repair, Self.mayAsk(environment: CLIProcess.environment()) {
            CommandContext.writeStdout(outcome.stdout)
            CommandContext.writeStderr(Self.question(repair, palette: ctx.appearance.palette))
            guard DoctorRepair.accepts(readLine()) else {
                throw ExitCode(outcome.exitCode)
            }
            await Self.perform(repair)
            guard let again = await collect() else { try ctx.failHomeMissing() }
            try ctx.emit(stdout: again.stdout, stderr: again.stderr, exitCode: again.exitCode)
        }
        try ctx.emit(
            stdout: outcome.stdout,
            stderr: outcome.stderr,
            exitCode: outcome.exitCode
        )
    }

    /// `  Fix it? rv runs rv service restart [Y/n] `, the command blue.
    static func question(_ repair: DoctorRepair, palette: Palette) -> String {
        let ink = Ink(palette)
        return "\n  Fix it? rv runs \(ink.command(repair.command)) \(ink.detail("[Y/n]")) "
    }

    /// Both ends a terminal, no agent markers, not CI (`KeysGate`).
    static func mayAsk(environment: [String: String]) -> Bool {
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        let gate = KeysGate.decide(
            interactive: interactive, agents: AgentHostMarkers.callingHosts(in: environment),
            ci: (environment["CI"] ?? "").isEmpty == false)
        return gate == .open
    }

    /// Runs the repair in this process, as typed; its own lines say how it
    /// went. Its exit code is not doctor's: the check that follows is.
    static func perform(_ repair: DoctorRepair) async {
        do {
            switch repair {
            case .setup:
                var setup = try Setup.parse([])
                try await setup.run()
            case .restart:
                var restart = try Restart.parse([])
                try restart.run()
            }
        } catch is ExitCode {
        } catch {
            CommandContext.writeStderr("rv: \(repair.command) failed: \(error)\n")
        }
    }
}
