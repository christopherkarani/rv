#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVIsolation
import RVPresentation
import RVTheme
import RVDomain

extension SetupRun {
    /// `rv uninstall` for a person: the steps, what rv kept with sizes,
    /// `Delete these too? [y/N]` (asked by `askDelete`, only at a terminal;
    /// nil keeps everything), then the last lines. `--purge` deletes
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
        startedAt: Date
    ) -> SetupOutcome {
        let streams = write != nil
        let moves = animate && streams && InkMotion.allowed(environment: CLIProcess.environment(), isTerminal: true)
        var screen = UninstallScreen(steps: InkSteps(palette: palette, animate: moves, write: write ?? { _ in }))
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        func shown() -> String { streams ? "" : screen.steps.transcript }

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
        screen.removed(
            bin: layout.localBinDirectory, pathLines: first.pathLinesRemoved, keptPathLines: first.pathLinesKept,
            home: layout.home.rawValue)

        let kept = UninstallKept.measure(
            configDirectory: layout.configDirectory,
            otherDirectories: ownedDataDirectories(layout: layout, env: env),
            storedSecrets: first.leftovers.storedSecrets.count,
            keyStore: keyStoreWords,
            files: files)
        screen.kept(kept)

        var deleting = purge
        if purge == false, kept.rows.isEmpty == false, let askDelete {
            screen.steps.line()
            deleting = askDelete()
        }
        var purged = false
        var stderr = ""
        var exitCode: Int32 = 0
        if deleting, kept.rows.isEmpty == false || purge {
            if purge == false { screen.steps.line() }
            screen.steps.begin("Deleting your rv data")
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
        screen.goodbye(purged: purged, seconds: Date().timeIntervalSince(startedAt), hadKept: kept.rows.isEmpty == false)
        return SetupOutcome(stdout: shown(), stderr: stderr, exitCode: exitCode, emitted: streams)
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
