import ArgumentParser
import Foundation
import RVDomain
import RVHistory
import RVPolicy

/// `rv keys`: every key rv keeps, at a glance (`KeysGlance`).
struct Keys: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "keys",
        abstract: "Every key your agents use: where it goes, who used it last, what needs you.",
        subcommands: [KeysList.self, KeysForget.self],
        defaultSubcommand: KeysList.self
    )
}

struct KeysList: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "One line per key, from the calls rv logged. Never shows a value."
    )

    @OptionGroup var format: FormatFlags

    func run() throws {
        let ctx = CommandContext.current(command: "keys", format: format)
        let secrets = SecretsEnvironment.live(home: try ctx.requireHome())
        switch KeysListRun.report(secrets, now: Date()) {
        case .failure(let failure): try ctx.fail("rv keys: \(failure.message)\n", exitCode: failure.exitCode)
        case .success(let report):
            ctx.writeStdout(
                ctx.explicitRobot ? try RobotJSON.encode(report, options: .pretty) : KeysGlance.text(report, now: Date()))
        }
    }
}

enum KeysListRun {
    /// secrets.json and the last 30 days of `secret.use` rows. Reads no value.
    static func report(_ secrets: SecretsEnvironment, now: Date) -> Result<KeysGlance.Report, CommandFailure> {
        SecretsRun.configuration(secrets).map { configuration in
            let events = AuditLedger(configDirectory: secrets.configDirectory)
                .events(AuditFilter(since: now.addingTimeInterval(-KeysGlance.window), kinds: [AuditEventKind.secretUse.rawValue]))
            return KeysGlance.report(configuration.secrets, events: events, now: now)
        }
    }
}
