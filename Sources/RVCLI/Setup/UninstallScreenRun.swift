#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVMCP
import RVPresentation
import RVService
import RVTheme
import RVDomain
import RVPolicy
import RVAnalytics

/// What `rv uninstall` printed above the steps (its header, what rv did,
/// the pause line, the Touch ID step), so the header's count can be
/// rewritten from below.
struct UninstallOpened: Equatable, Sendable {
    /// Rows from the header line to the next line (header included).
    var headerRowsAbove: Int
    var headerRight: String?
    /// The day rv first came to this Mac, for `as rv found it on 7 Dec`.
    var since: Date?
    /// The screen's width for right-aligned text.
    var width: Int
}

extension SetupRun {
    /// `rv uninstall` for a person (bold pass B4–B7): the install record
    /// played backwards with the count in the header falling to 0, a
    /// second look, what rv kept with sizes, `Delete these too? (y/N)`
    /// (only at a terminal; nil keeps everything), the one-key reason
    /// (only at a terminal), then the last lines. `--purge` deletes
    /// without asking. The deletes are `--purge`'s own, run as a second
    /// pass once rv itself is gone.
    static func prettyUninstall(
        _ env: SetupEnvironment,
        removeModels: Bool,
        purge: Bool,
        palette: Palette,
        animate: Bool,
        write: (@Sendable (String) -> Void)?,
        askDelete: (() -> Bool)?,
        askReason: (() -> Int?)? = nil,
        opened: UninstallOpened? = nil,
        startedAt: Date
    ) -> SetupOutcome {
        // Read before anything goes: a purge takes the opt-out and the id
        // with it, and asking for them afterwards would read "analytics is
        // on" and make a new id in the folder it just deleted.
        let analytics = askReason == nil ? nil : env.leaveAnalytics(env.home)
        let streams = write != nil
        let moves = animate && streams && InkMotion.allowed(environment: CLIProcess.environment(), isTerminal: true)
        var steps = InkSteps(palette: palette, animate: moves, write: write ?? { _ in })
        steps.margin = "  "
        steps.columns = opened?.width ?? 0
        if moves { steps.screenRows = terminalRows(isTerminal: true) }
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        let home = layout.home.rawValue
        let config = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        let parked = env.parked()
        let plan = TakeBackPlan.make(.live(env: env))
        let found = opened?.since ?? InstallRecord.read(configDirectory: layout.configDirectory).since
        var screen = UninstallScreen(
            steps: steps, plan: plan, headerRowsAbove: opened?.headerRowsAbove ?? 0, headerRight: opened?.headerRight)
        let width = opened?.width ?? 66
        func shown() -> String { streams ? "" : screen.steps.transcript }

        screen.takingBack()

        // 1. Parked folders and boxes that never closed come home first;
        //    one that can't stops everything before anything is removed.
        if let stuck = parked.first(where: { if case .stuck = $0.kind { true } else { false } }),
           case .stuck(let original) = stuck.kind {
            screen.parkedStarting(1)
            screen.parkedStuck(
                stuck.folder,
                why: "\(SetupScreenWords.tilde(original, home: home)) is there now; rv won't put one over the other",
                home: home)
            return SetupOutcome(stdout: shown(), exitCode: ExitStatus.stopped.rawValue, emitted: streams)
        }
        let homing = parked.filter { $0.kind != .unknown }
        if homing.isEmpty == false {
            #if os(macOS)
            screen.parkedStarting(homing.count)
            #else
            screen.boxesStarting(homing.count)
            #endif
            for folder in homing {
                if let why = bringHome(folder, env: env) {
                    #if os(macOS)
                    screen.parkedStuck(folder.folder, why: why, home: home)
                    #else
                    screen.boxStuck(folder.folder, why: why, home: home)
                    #endif
                    return SetupOutcome(stdout: shown(), exitCode: ExitStatus.stopped.rawValue, emitted: streams)
                }
            }
            #if os(macOS)
            screen.parkedHome(homing.map { folder in
                if case .saved(let original) = folder.kind { return original }
                return folder.folder
            }, home: home)
            #else
            screen.boxesClosed(homing.map(\.folder), home: home)
            #endif
        }
        screen.boxWorkLeft(ProjectCopiesLeft.find(configurationDirectory: config), home: home)
        screen.parkedUnknown(parked.filter { $0.kind == .unknown }.map(\.folder), home: home)

        // 2. MCP servers `rv mcp add` adopted go back to their apps, so no
        //    app is left pointing at an rv that is gone.
        let adopted = plan.items(in: .mcp)
        if adopted.isEmpty == false {
            screen.mcpStarting()
            switch MCPHostSetup.undo(host: nil, servers: nil, configDirectory: config) {
            case .success:
                screen.mcpGivenBack(servers: adopted.count, apps: Set(adopted.map(\.label)).count)
            case .failure(let error):
                screen.mcpStuck(error.message)
                return SetupOutcome(stdout: shown(), exitCode: ExitStatus.stopped.rawValue, emitted: streams)
            }
        }

        // 3–6. Agents, services, files, the PATH line.
        let first: UninstallPerformed
        do {
            first = try uninstallPerform(
                env, removeModels: removeModels, purge: false, appearance: .robot, clock: ZeroSetupCeremonyClock(),
                animate: false, write: nil, phases: &screen)
        } catch {
            screen.failed()
            let output = setupFailureOutput(error, command: .uninstall)
            return SetupOutcome(stdout: shown(), stderr: output.stderr, exitCode: output.exitCode, emitted: streams)
        }
        if first.ownedPathStillExists {
            screen.failed()
            let output = setupFailureOutput(.ownedPathStillExists, command: .uninstall)
            return SetupOutcome(
                stdout: shown(), stderr: output.stderr + first.leftovers.note, exitCode: output.exitCode,
                emitted: streams)
        }

        // 7. A second look before it says rv is off.
        screen.lookingAgain()
        let left = lookAgain(env: env, layout: layout, files: files)
            + first.gitHooksKept.map { gitHookLeft($0, home: home) }
        screen.lookedAgain(left)

        let kept = UninstallKept.measure(
            configDirectory: layout.configDirectory,
            otherDirectories: ownedDataDirectories(layout: layout, env: env),
            storedSecrets: first.leftovers.storedSecrets.count,
            keyStore: keyStoreWords,
            files: files)
        screen.steps.line()
        screen.verdict(
            seconds: Date().timeIntervalSince(startedAt), found: found,
            purged: purge || kept.rows.isEmpty, clean: left.isEmpty)
        screen.kept(kept, width: width)

        var deleting = purge
        if purge == false, kept.rows.isEmpty == false, let askDelete {
            deleting = askDelete()
        }
        var purged = false
        var stderr = ""
        var exitCode: Int32 = left.isEmpty ? 0 : EX_UNAVAILABLE
        if deleting, kept.rows.isEmpty == false || purge {
            screen.steps.begin("Deleting what rv kept")
            var quiet = QuietUninstallPhases()
            let second = try? uninstallPerform(
                env, removeModels: true, purge: true, servicesStopped: true, appearance: .robot,
                clock: ZeroSetupCeremonyClock(), animate: false, write: nil, phases: &quiet)
            if let second, second.leftovers.purgeFailed == false, second.ownedPathStillExists == false {
                purged = true
                let freed = kept.totalBytes.map { UninstallKept.size($0) + " freed " } ?? ""
                let words = kept.rows.isEmpty ? "Deleted rv's data" : "Deleted \(kept.names)"
                screen.steps.finish(minimum: UninstallScreen.minimumNs) {
                    .done(words, detail: freed + (Ink.worthTiming($0) ?? ""))
                }
            } else {
                screen.steps.finish(minimum: UninstallScreen.minimumNs) { _ in .watched("Couldn't delete all of it") }
                stderr = second?.leftovers.note ?? ""
                exitCode = EX_UNAVAILABLE
            }
        }
        if purged == false {
            // What a reinstall reads back: when rv left, and what it gave back.
            LeftNote.write(
                LeftNote(
                    leftAt: Date(), version: ProductVersion.semver, mcpServers: adopted.count,
                    mcpApps: Set(adopted.map(\.label)).count, kept: kept.summary.isEmpty ? nil : kept.summary),
                configDirectory: layout.configDirectory)
        }

        // The one-key reason: a person at a terminal only, never an agent.
        if let askReason {
            screen.steps.line()
            let digit = askReason()
            let sent = digit.map { sendLeaveReason($0, through: analytics) } ?? false
            screen.reason(digit, sent: sent)
        }
        screen.goodbye(purged: purged)
        return SetupOutcome(stdout: shown(), stderr: stderr, exitCode: exitCode, emitted: streams)
    }

    static func gitHookLeft(_ hook: String, home: String) -> String {
        "rv's block in \(SetupScreenWords.tilde(hook, home: home))"
    }

    /// `rv uninstall --json` and `--robot`: the steps `prettyUninstall`
    /// takes, in its order, with one line at the end and no questions.
    static func robotUninstall(_ env: SetupEnvironment, removeModels: Bool, purge: Bool) -> SetupOutcome {
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        let home = layout.home.rawValue
        let config = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        func stopped(_ what: String) -> SetupOutcome {
            SetupOutcome(
                stdout: "", stderr: CLIErrorLine.text("nothing was removed: \(what)"), exitCode: ExitStatus.stopped.rawValue)
        }
        func shown(_ path: String) -> String { SetupScreenWords.tilde(path, home: home) }

        // 1. Parked folders and boxes, a stuck one before any is moved.
        let parked = env.parked()
        for folder in parked {
            if case .stuck(let original) = folder.kind {
                return stopped(
                    "\(shown(folder.folder)) can't go back; \(shown(original)) is there now, "
                        + "and rv won't put one over the other")
            }
        }
        for folder in parked where folder.kind != .unknown {
            if let why = bringHome(folder, env: env) {
                // Linux: the project never left, so only the box is in the way.
                return stopped(shown(folder.folder)
                    + (WorkspaceKeeping.here == .copy ? "'s box can't be closed; \(why)" : " can't go back; \(why)"))
            }
        }
        var note = parked.filter { $0.kind == .unknown }.map {
            "\(CommandVocabulary.Glyph.watched.rawValue) Left \(shown($0.folder)) where it is: "
                + "rv doesn't know where it came from.\n"
        }.joined()
        note += ProjectCopiesLeft.find(configurationDirectory: config).map { copy in
            "\(CommandVocabulary.Glyph.watched.rawValue) Left \(shown(copy.path)) where it is: a box's work that may not be in "
                + "\(copy.project.map(shown) ?? "its project").\n"
        }.joined()

        // 2. Adopted MCP servers go back to their apps.
        let adopted = MCPHostSetup.adoptedRecords(configDirectory: config)
        if adopted.isEmpty == false,
           case .failure(let error) = MCPHostSetup.undo(host: nil, servers: nil, configDirectory: config) {
            return stopped("your MCP servers could not go back to their apps: \(error.message)")
        }

        // 3-6. Agents, services, files, the PATH line.
        let done: UninstallPerformed
        do {
            var quiet = QuietUninstallPhases()
            done = try uninstallPerform(
                env, removeModels: removeModels, purge: purge, appearance: .robot, clock: ZeroSetupCeremonyClock(),
                animate: false, write: nil, phases: &quiet)
        } catch {
            let output = setupFailureOutput(error, command: .uninstall)
            return SetupOutcome(stdout: "", stderr: note + output.stderr, exitCode: output.exitCode)
        }
        if done.ownedPathStillExists {
            let output = setupFailureOutput(.ownedPathStillExists, command: .uninstall)
            return SetupOutcome(
                stdout: "", stderr: note + output.stderr + done.leftovers.note, exitCode: output.exitCode)
        }

        // 7. A second look before it says rv is gone.
        let left = lookAgain(env: env, layout: layout, files: files) + done.gitHooksKept.map { gitHookLeft($0, home: home) }
        if left.isEmpty == false {
            note += "\(CommandVocabulary.Glyph.watched.rawValue) Looked again: \(left.joined(separator: ", ")) still here\n"
        }
        for file in done.pathLinesKept {
            note += "\(CommandVocabulary.Glyph.watched.rawValue) rv's PATH line is still in \(shown(file)); "
                + "take out the line that ends with \(InstallerPathLine.marker)\n"
        }
        if purge == false {
            let kept = UninstallKept.measure(
                configDirectory: layout.configDirectory,
                otherDirectories: ownedDataDirectories(layout: layout, env: env),
                storedSecrets: done.leftovers.storedSecrets.count, keyStore: keyStoreWords, files: files)
            LeftNote.write(
                LeftNote(
                    leftAt: Date(), version: ProductVersion.semver, mcpServers: adopted.count,
                    mcpApps: Set(adopted.map(\.host)).count, kept: kept.summary.isEmpty ? nil : kept.summary),
                configDirectory: layout.configDirectory)
        }
        var text = done.text
        if left.isEmpty == false, var report = done.report {
            report.incomplete = true
            text = SetupFormat.uninstallStdout(report: report, appearance: .robot).text
        }
        return SetupOutcome(
            stdout: text,
            stderr: note + keptModelsNote(layout: layout, files: files) + done.leftovers.note,
            exitCode: done.leftovers.purgeFailed || left.isEmpty == false ? EX_UNAVAILABLE : 0)
    }

    /// Brings one parked folder or unclosed box home. nil when it is home;
    /// otherwise why it can't come home (nothing else has been touched).
    static func bringHome(_ folder: UninstallParked, env: SetupEnvironment) -> String? {
        if folder.kind == .box {
            // One rv doesn't list by now has closed, unless it is still there.
            return UninstallBoxes.close(folder.folder, home: env.home)
                ?? (env.parked().contains(folder) ? "its box is still open" : nil)
        }
#if os(macOS)
        let home = env.home.rawValue
        switch folder.kind {
        case .saved(let original):
            return WorkspaceHosts.putBack(saved: folder.folder, original: original, home: home)
                ? nil : "something is at \(SetupScreenWords.tilde(original, home: home)) now"
        case .stuck(let original):
            return "\(SetupScreenWords.tilde(original, home: home)) is there now"
        case .box, .unknown:
            return nil
        }
#else
        return nil
#endif
    }

    /// What is still running or wired in after an uninstall, in a
    /// person's words; empty when nothing is.
    static func lookAgain(env: SetupEnvironment, layout: OwnedPaths, files: FileOps) -> [String] {
        var left: [String] = []
        if let snapshot = try? inspectInstallations(layout: layout, env: env),
           HookHost.setupSlotOrder.contains(where: { snapshot.state(for: $0) == .wired }) {
            left.append("an agent's hook")
        }
        let services = [evaluateServicePath(layout: layout, supervisor: env.supervisor), layout.judgeLaunchAgent,
                        layout.custodianLaunchAgent, keeperLaunchAgent(layout), AgentWatch.plistPath(layout: layout),
                        layout.auditForwardLaunchAgent] + layout.auditForwardUnits
        if services.contains(where: { files.fileExists($0) }) { left.append("a service file") }
        if files.fileExists(layout.localRv) || files.fileExists(layout.localRvd) { left.append("rv's binaries") }
        // For another HOME, rv never stopped a service: a running rvd is the
        // login home's, not this install's.
        if env.managesService, env.rvdStillRunning() { left.append("rvd") }
        return left
    }

    /// Live `SetupEnvironment.rvdStillRunning`: rvd exits once launchd lets
    /// go of it, so it gets a moment before it counts as still here.
    static func rvdStillRunning() -> Bool {
#if os(macOS)
        guard let pids = runningRVDaemonPIDs(), pids.contains(where: { $0 != getpid() }) else { return false }
        for _ in 0..<20 {
            usleep(100_000)
            if runningRVDaemonPIDs()?.contains(where: { $0 != getpid() }) != true { return false }
        }
        return true
#else
        return false
#endif
    }

    /// Live `SetupEnvironment.leaveAnalytics`: nil when analytics is off or
    /// this machine has no id. Writes nothing.
    static func liveLeaveAnalytics(home: HomeDirectory) -> AnalyticsCoordinator? {
        var environment = CLIProcess.environment()
        environment["HOME"] = home.rawValue
        return AnalyticsBootstrap.makeLive(
            productVersion: ProductVersion.semver, createsIdentity: false, environment: environment)
    }

    /// Sends the digit only, and only when analytics was on.
    static func sendLeaveReason(_ digit: Int, through coordinator: AnalyticsCoordinator?) -> Bool {
        guard let coordinator else { return false }
        let result = Locked(false)
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            let sent = await coordinator.captureLeaveReason(digit)
            result.withLock { $0 = sent }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        return result.value
    }

    /// Where rv's stored key values live, in the words a person knows.
    static var keyStoreWords: String {
#if os(macOS)
        "your Keychain"
#else
        "your keyring"
#endif
    }
}
