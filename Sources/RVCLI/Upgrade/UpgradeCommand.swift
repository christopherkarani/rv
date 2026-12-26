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

    @Flag(name: .customLong("undo"), help: "Switch back to the version before this one. It stays on this Mac after an upgrade.")
    var undo = false

    @Flag(name: .customLong("list"), help: "The versions kept on this Mac.")
    var list = false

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
        let ink = Ink(resolved.appearance.palette)
        if rehearse == false {
            guard let home = CLIProcess.home() else { throw ExitCode(ExitStatus.notFound.rawValue) }
            let status = Self.versions(
                steps: &steps, ink: ink, home: home.rawValue, list: list, undo: undo, now: Date(),
                setup: { Self.quietSetup(bin: VersionShelf(home: home.rawValue).bin) },
                proof: SetupProof.live(home: home),
                rehearse: { version in Self.rehearseKept(version, shelf: VersionShelf(home: home.rawValue)) })
            if status != 0 { throw ExitCode(status) }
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
        var changed = 0
        let status = await Self.rehearse(
            steps: &steps, screen: screen,
            rows: RehearsalLive.rows(configDirectory: configDirectory, now: Date()),
            ask: RehearsalLive.ask(home: home, now: Date()),
            askWithoutExceptions: RehearsalLive.ask(home: home, now: Date(), exceptions: false),
            isCore: RehearsalLive.isCore(),
            reported: { changed = $0.nowRuns.count + $0.nowStops.count }
        )
        Self.tellInstaller(environment, rows: steps.rowsWritten, changed: changed)
        if status != 0 { throw ExitCode(status) }
    }

    /// install.sh folds the rehearsal's rows into rv's verdict
    /// (`RV_INSTALL_ROWS_FILE`): "ROWS CHANGED". Best effort: without it
    /// install.sh leaves the lines above rv's alone.
    static func tellInstaller(_ environment: [String: String], rows: Int, changed: Int) {
        guard let path = environment["RV_INSTALL_ROWS_FILE"], path.hasPrefix("/") else { return }
        try? Data("\(rows) \(changed)\n".utf8).write(to: URL(fileURLWithPath: path))
    }

    /// install.sh's lead (`RV_INSTALL_LEAD`, spaces only), else two spaces.
    static func margin(_ environment: [String: String]) -> String {
        guard let lead = environment["RV_INSTALL_LEAD"], lead.count <= 4, lead.allSatisfy({ $0 == " " }) else { return "  " }
        return lead
    }

    /// `--list`, `--undo`, or a bare `rv upgrade`: forward to a kept newer
    /// version when there is one, else where the newest comes from.
    static func versions(
        steps: inout InkSteps, ink: Ink, home: String, list: Bool, undo: Bool, now: Date,
        setup: @escaping () -> Int32, proof: @escaping () -> SetupProofOutcome,
        rehearse: (String) -> Int32
    ) -> Int32 {
        let shelf = VersionShelf(home: home)
        let current = ProductVersion.semver
        var screen = UpgradeScreen(ink: ink)
        screen.width = max(40, min(steps.columns > 0 ? steps.columns - 2 : 66, 66))
        if list {
            steps.line(ink.header("upgrade", note: current, right: "\(shelf.kept().count) kept", width: screen.width))
            steps.line()
            for line in screen.list(current: current, kept: shelf.kept(), now: now) { steps.row(line) }
            return 0
        }
        let target = undo ? shelf.previous(before: current) : shelf.next(after: current)
        guard let target else {
            steps.line(ink.header("upgrade", note: current, width: screen.width))
            steps.line()
            if undo {
                steps.line(steps.margin + "Nothing to switch back to. An upgrade keeps the version it replaced here.")
            } else {
                steps.line(ink.hint("Get the newest:", command: installCommand))
            }
            return 0
        }
        if undo == false {
            // Forward: the kept version rehearses first, as a download does.
            steps.line(screen.header(from: current, to: target.version))
            steps.line()
            let rehearsed = rehearse(target.version)
            if rehearsed == lostCoreStop { return lostCoreStop }
            steps.line()
        } else {
            steps.line(screen.header(from: current, to: target.version))
            steps.line()
        }
        let switcher = UpgradeSwitch(shelf: shelf, current: current, setup: setup, proof: proof)
        return paintSwitch(to: target.version, back: undo, switcher: switcher, steps: &steps, screen: screen, now: now)
    }

    static func paintSwitch(
        to target: String, back: Bool, switcher: UpgradeSwitch, steps: inout InkSteps, screen: UpgradeScreen, now: Date
    ) -> Int32 {
        let ink = screen.ink
        let current = switcher.current
        steps.beginGroup(steps: 2)
        steps.begin(back ? "Switching back" : "Switching")
        let moved: UpgradeSwitch.Moved
        do {
            moved = try switcher.move(to: target)
        } catch is UpgradeSwitch.NotStarted {
            // Nothing has moved: the version on is whole, and needs no way back.
            steps.finish { _ in .stopped("Couldn't switch to \(target)") }
            steps.dropGroup()
            return ended(.putBack(why: "rv couldn't keep \(current) here first"), current: current, steps: &steps, ink: ink)
        } catch {
            // A half-placed version: the leaving one goes back as a whole.
            let (outcome, _) = switcher.prove(UpgradeSwitch.Moved(seconds: 0, setupStatus: 1), target: target)
            steps.finish { _ in .stopped("Couldn't switch to \(target)") }
            steps.dropGroup()
            return ended(outcome, current: current, steps: &steps, ink: ink)
        }
        let words = back ? "Switched back to \(target)" : "Switched to \(target)"
        steps.finish { _ in .done(SetupScreen.column(words), detail: "in \(max(1, Int((moved.seconds * 1000).rounded()))) ms") }
        steps.begin("Testing a stop with \(target)")
        let (outcome, answer) = switcher.prove(moved, target: target)
        guard case .switched = outcome else {
            steps.finish { _ in .stopped(answer == .letThrough ? "\(target) let the test stop through" : "\(target)'s rvd didn't answer") }
            steps.dropGroup()
            return ended(outcome, current: current, steps: &steps, ink: ink)
        }
        steps.finish { seconds in
            .done(SetupScreen.column("Test stop"), detail: "\(SetupProof.command) stopped by \(target)" + (Ink.worthTiming(seconds).map { " " + $0 } ?? ""))
        }
        steps.foldGroup("rv \(target) is guarding this Mac")
        if steps.animate {
            steps.rewrite(rowsUp: steps.rowsWritten, screen.header(from: current, to: target, pill: .on))
        }
        steps.line()
        for line in screen.list(current: target, kept: switcher.shelf.kept(), now: now) { steps.row(line) }
        steps.line()
        steps.line(back ? ink.hint("Go forward again:", command: "rv upgrade") : ink.hint("Changed your mind:", command: "rv upgrade --undo"))
        return 0
    }

    private static func ended(_ outcome: UpgradeSwitch.Outcome, current: String, steps: inout InkSteps, ink: Ink) -> Int32 {
        steps.line()
        switch outcome {
        case .switched:
            return 0
        case .putBack(let why):
            steps.line(steps.margin + ink.detail(why + "."))
            steps.line(steps.margin + ink.name("rv \(current) is still guarding this Mac. Nothing changed."))
            return lostCoreStop
        case .broken(let why):
            steps.line(steps.margin + ink.detail(why + ", and \(current) couldn't come back."))
            steps.line(ink.hint("What to do:", command: "rv doctor"))
            return ExitStatus.stopped.rawValue
        }
    }

    /// The version's own setup, quiet: it rewrites hooks the way it knows
    /// them and waits for its rvd (exit 0 once rvd answers).
    static func quietSetup(bin: URL) -> Int32 {
        let process = Process()
        process.executableURL = bin.appendingPathComponent("rv")
        process.arguments = ["setup"]
        var environment = CLIProcess.environment()
        environment["RV_FROM_INSTALL"] = "rollback"
        process.environment = environment
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return ExitStatus.stopped.rawValue }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// A kept version's rehearsal, run by that version from the shelf.
    static func rehearseKept(_ version: String, shelf: VersionShelf) -> Int32 {
        let process = Process()
        process.executableURL = shelf.root.appendingPathComponent(version).appendingPathComponent("rv")
        process.arguments = ["upgrade", "--rehearse"]
        var environment = CLIProcess.environment()
        environment["RV_INSTALL_FROM_VERSION"] = ProductVersion.semver
        process.environment = environment
        do { try process.run() } catch { return ExitStatus.stopped.rawValue }
        process.waitUntilExit()
        return process.terminationStatus
    }

    static let installCommand = "curl -fsSL https://rykanv.com/install | sh"
    /// The same install with install.sh's rehearsal left out.
    static let installAnywayCommand = "curl -fsSL https://rykanv.com/install | RV_INSTALL_REHEARSE=0 sh"

    /// Paints the rehearsal and returns its exit status.
    static func rehearse(
        steps: inout InkSteps,
        screen: RehearsalScreen,
        rows: (rows: [Rehearsal.Row], skipped: Int),
        ask: Rehearsal.Ask,
        askWithoutExceptions: Rehearsal.Ask? = nil,
        isCore: (String) -> Bool,
        now: Date = Date(),
        reported: (Rehearsal.Report) -> Void = { _ in }
    ) async -> Int32 {
        let counter = Locked<(done: Int64, total: Int64)?>(nil)
        steps.beginProgress(
            RehearsalScreen.progressWords, column: 14, cells: 10,
            progress: { counter.withLock { $0 } },
            tail: { done, total in screen.progressTail(done: done, total: total) }
        )
        let started = ContinuousClock.now
        let report = await Rehearsal.run(
            rows: rows.rows, skipped: rows.skipped, ask: ask, askWithoutExceptions: askWithoutExceptions, isCore: isCore
        ) { done, total in
            counter.withLock { $0 = (Int64(done), Int64(total)) }
        }
        let took = started.duration(to: .now)
        let seconds = Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
        steps.finish { _ in screen.result(report, seconds: seconds) }
        for line in screen.changes(report, now: now) { steps.line(line, pause: 350_000_000) }
        for line in screen.lost(report, now: now) { steps.line(line, pause: 160_000_000) }
        reported(report)
        if report.safe == false {
            // A release can drop a stop on purpose (a false positive): the
            // owner may still take it, and nothing else says how.
            steps.line()
            steps.line(screen.ink.hint("Switch anyway:", command: installAnywayCommand))
        }
        return report.safe ? 0 : lostCoreStop
    }
}
