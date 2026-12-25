import ArgumentParser
import Foundation
import RVHistory
import RVPolicy
import RVDomain

/// `rv box sent`. Not a registered subcommand: `BoxCommand` hands it the
/// words after `sent`.
struct BoxSentCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "sent",
        abstract: "What the agent in this project's box sent out."
    )

    @OptionGroup
    var format: FormatFlags

    @Flag(name: .long, help: "Every session of this project in the last 30 days, not only the last one.")
    var all = false

    func run() throws {
        let ctx = CommandContext.current(command: "box sent", format: format)
        let home = try ctx.requireHome()
        let report = BoxSentRun.report(home: home.rawValue, all: all, now: Date())
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(report, options: .compactISO8601) + "\n")
        } else {
            ctx.writeStdout(BoxSentGlance.text(report))
        }
    }
}

enum BoxSentRun {
    /// This folder's project, as `rv box` finds it, and its rows. A folder
    /// rv box would refuse (home, /) reads as itself and so finds no session.
    static func report(home: String, all: Bool, now: Date) -> BoxSentGlance.Report {
        // As `rv box` reads it: a shell that was in the project when its box
        // opened sits in the folder rv set aside.
        let current = FileManager.default.currentDirectoryPath
        #if os(macOS)
        let directory = BoxRun.live()?.workingDirectory ?? current
        #else
        let directory = BoxRun.workingDirectory(
            current: current, shellPWD: CLIProcess.environment()["PWD"], resolve: BoxRun.canonical) ?? current
        #endif
        let passwd = BoxRun.passwdHome()?.rawValue ?? home
        let project = (try? BoxPlan.projectRoot(
            from: directory, home: passwd, homeAliases: BoxRun.homeAliases(passwd),
            hasGitEntry: { FileManager.default.fileExists(atPath: "\($0)/.git") }, identity: BoxRun.identity
        ).get()) ?? directory
        let since = now.addingTimeInterval(-BoxSentGlance.window)
        let events = HomeDirectory.configRoot(for: home).map { directory in
            AuditLedger(configDirectory: directory).events(AuditFilter(
                since: since,
                kinds: ["workspace", AuditEventKind.secretUse.rawValue, AuditEventKind.egressUpload.rawValue,
                    AuditEventKind.egressDenied.rawValue]))
        } ?? []
        return BoxSentGlance.report(project: project, events: events, scope: all ? .all : .lastSession, now: now)
    }
}
