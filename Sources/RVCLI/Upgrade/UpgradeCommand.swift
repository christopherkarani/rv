import ArgumentParser
import Foundation
import RVDomain
import RVService
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// `rv upgrade`: a new version rehearses on this Mac's last week before it
/// guards anything (bold pass B10, B11).
///
/// `--rehearse` is install.sh's: it runs this binary from the download,
/// before the swap, and reads the exit status. 0: switch (same answers, or
/// changes that are shown). 70: a core stop would get through, so nothing
/// switches. Anything else: the rehearsal couldn't run, and the test stop
/// alone decides.
struct Upgrade: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "upgrade",
        abstract: "Get the newest rv. It rehearses on your last 7 days of commands before it switches."
    )

    @Flag(name: .customLong("rehearse"), help: .hidden)
    var rehearse = false

    @Flag(name: .customLong("plain"), help: "Disable color.")
    var plain = false

    @Flag(name: .customLong("no-color"), help: "Disable color.")
    var noColor = false

    /// The exit status for a lost core stop: the same 70 rv setup exits
    /// with when the test stop gets through (`ExitStatus.kept`).
    static let lostCoreStop = EX_SOFTWARE

    func run() async throws {
        let resolved = CeremonyCLI.appearance(json: false, robot: false, plain: plain, noColor: noColor)
        var steps = InkSteps.stdout(palette: resolved.appearance.palette)
        let environment = CLIProcess.environment()
        steps.margin = Self.margin(environment)
        guard rehearse else {
            let ink = Ink(resolved.appearance.palette)
            steps.line(ink.header("upgrade", note: ProductVersion.semver, width: 66))
            steps.line()
            steps.line("  " + ink.detail("Get the newest:  ") + ink.command(Self.installCommand))
            return
        }
        // No home, no log to rehearse on: install.sh lets the test stop decide.
        guard let home = CLIProcess.home() else { throw ExitCode(ExitStatus.notFound.rawValue) }
        let screen = RehearsalScreen(
            ink: Ink(resolved.appearance.palette),
            from: environment["RV_INSTALL_FROM_VERSION"].flatMap { $0.isEmpty ? nil : String($0.prefix(32)) } ?? "this version",
            to: ProductVersion.semver,
            home: home.rawValue,
            margin: steps.margin
        )
        let configDirectory = URL(fileURLWithPath: home.rawValue).appendingPathComponent(".config/rv", isDirectory: true)
        let status = await Self.rehearse(
            steps: &steps, screen: screen,
            rows: RehearsalLive.rows(configDirectory: configDirectory, now: Date()),
            ask: RehearsalLive.ask(home: home, now: Date()),
            isCore: RehearsalLive.isCore()
        )
        if status != 0 { throw ExitCode(status) }
    }

    /// install.sh's lead (`RV_INSTALL_LEAD`, spaces only), else two spaces.
    static func margin(_ environment: [String: String]) -> String {
        guard let lead = environment["RV_INSTALL_LEAD"], lead.count <= 4, lead.allSatisfy({ $0 == " " }) else { return "  " }
        return lead
    }

    static let installCommand = "curl -fsSL https://rykanv.com/install | sh"

    /// Paints the rehearsal and returns its exit status.
    static func rehearse(
        steps: inout InkSteps,
        screen: RehearsalScreen,
        rows: (rows: [Rehearsal.Row], skipped: Int),
        ask: Rehearsal.Ask,
        isCore: (String) -> Bool,
        now: Date = Date()
    ) async -> Int32 {
        let counter = UnfairLock<(done: Int64, total: Int64)?>(nil)
        steps.beginProgress(
            RehearsalScreen.progressWords, column: 14, cells: 10,
            progress: { counter.withLock { $0 } },
            tail: { done, total in screen.progressTail(done: done, total: total) }
        )
        let started = ContinuousClock.now
        let report = await Rehearsal.run(rows: rows.rows, skipped: rows.skipped, ask: ask, isCore: isCore) { done, total in
            counter.withLock { $0 = (Int64(done), Int64(total)) }
        }
        let took = started.duration(to: .now)
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        steps.finish { _ in screen.result(report, seconds: seconds) }
        for line in screen.changes(report, now: now) { steps.line(line, pause: 350_000_000) }
        for line in screen.lost(report, now: now) { steps.line(line, pause: 160_000_000) }
        return report.safe ? 0 : lostCoreStop
    }
}
