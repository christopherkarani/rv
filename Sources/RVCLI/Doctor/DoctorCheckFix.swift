import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVTheme
#if os(macOS) || os(Linux)
import RVIsolation
#endif

/// Runs the checks' fixes after the person's yes, at a terminal only
/// (`Doctor.mayAsk`). Each prints its own line: `✓` when it finished,
/// `✕` and the next step when it did not, never a `✓` it did not earn.
enum DoctorCheckFix {
    static func elapsed(since start: ContinuousClock.Instant) -> Double {
        let parts = start.duration(to: .now).components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    static func write(_ line: String) { CommandContext.writeStderr(line + "\n") }

    // MARK: - One yes

    static func run(_ actions: [DoctorCheckAction], palette: Palette) {
        for action in actions { run(action, palette: palette) }
    }

    static func run(_ action: DoctorCheckAction, palette: Palette) {
        let ink = Ink(palette)
        let started = ContinuousClock.now
        switch action {
        case .repin:
            return
        case .reloadCustodian:
            let spinner = InkSpinner.start("Starting RVApprovals…", palette: palette)
            let ok = reloadCustodian()
            spinner.stop()
            write(ok ? ink.doneLine("Started RVApprovals", seconds: elapsed(since: started))
                : "\(ink.stopped) RVApprovals didn't start\n  " + ink.detail("next: ") + ink.command("rv setup"))
        case .tidyImageFiles:
            let spinner = InkSpinner.start("Clearing old box image files…", palette: palette)
            let moved = tidyImageFiles()
            spinner.stop()
            switch moved {
            case .some(let count) where count > 0:
                write(ink.doneLine(
                    "Cleared \(count == 1 ? "1 old box image file" : "\(count) old box image files") "
                        + ink.detail("· in rv's trash for \(BoxTidyDays.days) days"), seconds: elapsed(since: started)))
            default:
                write("\(ink.stopped) No box image file could go: each one is new, named by a box, or attached\n  "
                    + ink.detail("see what is there: ") + ink.command("rv box tidy"))
            }
        case .prepareAgentImage(let reference, let version):
            write(ink.detail("Downloading the agent image \(version)…"))
            if prepareImage(reference) {
                write(ink.doneLine("Downloaded the agent image \(version)", seconds: elapsed(since: started)))
            } else {
                write("\(ink.stopped) The agent image \(version) didn't download\n  " + ink.detail("try again: ")
                    + ink.command("rv-microvm prepare --image \(reference)"))
            }
        case .restartJudge:
            let spinner = InkSpinner.start("Restarting the judge pool…", palette: palette)
            let ok = restartJudge()
            spinner.stop()
            write(ok ? ink.doneLine("Restarted the judge pool", seconds: elapsed(since: started))
                : "\(ink.stopped) The judge pool didn't restart\n  " + ink.detail("next: ") + ink.command("rv setup"))
        case .stopVMs(let vms):
            BoxHelperFix.stopVMs(vms, palette: palette)
        case .turnOnPlugin(let host):
            let agent = host.agentName
            let spinner = InkSpinner.start("Turning on rv's plugin in \(agent)…", palette: palette)
            let ok = turnOnPlugin(host)
            spinner.stop()
            write(ok ? ink.doneLine("Turned on rv's plugin in \(agent)", seconds: elapsed(since: started))
                : "\(ink.stopped) \(agent) didn't turn on rv's plugin\n  " + ink.detail("see why: ")
                    + ink.command(HookOffWords.turnOnCommand(host)))
            if ok, host == .openclaw {
                write("  " + ink.detail("a Gateway that is running loads it after: ") + ink.command("openclaw gateway restart"))
            }
        case .putBackFolders(let folders):
            // The same HOME the scan that found them used.
            let home = CLIProcess.environment()["HOME"]
            for folder in folders {
                let name = DoctorEnvironment.parked(
                    [ParkedSavedFolder(path: folder.saved, modified: nil, original: folder.original, originalFree: true)],
                    home: home, now: Date()).first
                let was = name?.was ?? folder.original
                if putBack(folder, home: home) {
                    write(ink.doneLine("Put \(was) back " + ink.detail("· nothing deleted"), seconds: elapsed(since: started)))
                } else {
                    write("\(ink.stopped) \(was) didn't go back: something is there now, or its box is open\n  "
                        + ink.detail("look inside: ") + ink.command("open \(name?.path ?? folder.saved)"))
                }
            }
        }
    }

    /// Renames one set-aside folder back, rechecked first (macOS only).
    static func putBack(_ folder: DoctorPutBack, home: String?) -> Bool {
        #if os(macOS)
        guard let home else { return false }
        return WorkspaceHosts.putBack(saved: folder.saved, original: folder.original, home: home)
        #else
        return false
        #endif
    }

    /// `rv setup`'s own step: rewrite and load `dev.rv.mcp-custodian`.
    static func reloadCustodian() -> Bool {
        #if os(macOS)
        guard let env = SetupEnvironment.live() else { return false }
        do {
            try SetupRun.writeCustodianLaunchAgent(
                env: env, layout: OwnedPaths(home: env.home), files: FileOps(fileManager: env.fileManager))
            return true
        } catch {
            return false
        }
        #else
        return false
        #endif
    }

    /// `rv setup`'s own step for the pool: rewrite and reload `dev.rv.judge`.
    static func restartJudge() -> Bool {
        #if os(macOS)
        guard let env = SetupEnvironment.live() else { return false }
        return SetupRun.writeJudgeLaunchAgent(
            env: env, layout: OwnedPaths(home: env.home), files: FileOps(fileManager: env.fileManager)) == nil
        #else
        return false
        #endif
    }

    /// `rv box tidy`'s plan, limited to image files nothing has attached:
    /// an attached image is never detached here. The plan is read now
    /// (after the yes), and attachment is checked again before each move.
    /// The count moved, nil when tidy may move nothing now.
    static func tidyImageFiles() -> Int? {
        #if os(macOS)
        guard let home = BoxRun.passwdHome() else { return nil }
        let trash = BoxTrash(configDirectory: RVPolicyPaths.configDirectory(home: home))
        let now = Date()
        let plan = onlyUnattachedFiles(BoxTidy.plan(WorkspaceHosts.tidyScan(trash: trash), now: now))
        guard plan.hold == nil, plan.moves.isEmpty == false else { return nil }
        let outcome = BoxTidy.apply(
            plan, trash: trash, now: now, attachedNow: WorkspaceHosts.attachedImageNames, detach: { _ in false })
        return outcome.moved
        #else
        return nil
        #endif
    }

    #if os(macOS) || os(Linux)
    /// A tidy plan with only its unattached image files: no attached image,
    /// no trash emptied.
    static func onlyUnattachedFiles(_ plan: BoxTidyPlan) -> BoxTidyPlan {
        BoxTidyPlan(
            kept: plan.kept,
            moves: plan.moves.filter { if case .imageFile = $0 { return true } else { return false } },
            expired: [], hold: plan.hold)
    }
    #endif

    /// The agent's own command, then the agent's own word that it is on.
    static func turnOnPlugin(_ host: HookHost) -> Bool {
        guard let env = SetupEnvironment.live() else { return false }
        env.turnOnPlugins([host])
        return env.hookUse([host])[host] == .on
    }

    /// `rv-microvm prepare`, its progress on stderr.
    static func prepareImage(_ reference: String) -> Bool {
        #if os(macOS)
        guard let options = MicroVMLaunchOptions(image: reference) else { return false }
        do {
            _ = try WorkspaceMicroVM.prepare(options, project: FileManager.default.currentDirectoryPath)
            return true
        } catch {
            write("\(CommandVocabulary.Glyph.stopped.rawValue) \(CLIErrorLine.sentence(error.message))")
            return false
        }
        #else
        return false
        #endif
    }

    // MARK: - The password tier

    /// The list shown before the one password question.
    static func adminList(_ actions: [DoctorCheckAction], palette: Palette) -> String {
        let ink = Ink(palette)
        let lines = ["", "  " + ink.detail("With your Mac password, rv will:")] + actions.map { "    · \($0.step)" }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `  Pin this rv? macOS asks for your Mac password once. [Y/n] `
    static func adminQuestion(_ actions: [DoctorCheckAction], palette: Palette) -> String {
        let ink = Ink(palette)
        let lead = actions.count == 1 && actions.allSatisfy { if case .repin = $0 { true } else { false } }
            ? "Pin this rv?" : "Run these \(actions.count) admin fixes?"
        return "  \(lead) \(ink.detail("macOS asks for your Mac password once.")) \(ink.detail("[Y/n]")) "
    }

    /// Every admin step in ONE privileged run. Before it, each binary a
    /// re-pin names is checked again here; the root step checks them once
    /// more right before the write.
    static func runAdmin(_ actions: [DoctorCheckAction], palette: Palette) {
        let ink = Ink(palette)
        // Only the person at their own terminal starts a password prompt
        // (security review S2): checked again right before it.
        guard Doctor.mayAsk(environment: CLIProcess.environment()) else {
            write("  \(ink.stopped) Not pinned: rv asks for your password only at your own terminal")
            return
        }
        #if os(macOS)
        for case .repin(let repin) in actions {
            for binary in repin.binaries {
                let now = TrustRepinProbe.signature(binary.path)
                guard case .developerID(let identifier, let team, _) = now.signature, identifier == binary.identifier,
                      team == repin.team, now.hardenedRuntime, now.injectionFree
                else {
                    write("\(ink.stopped) Not pinned: \(binary.path) changed since rv looked, and it is no longer "
                        + "Developer ID \(binary.identifier) from \(repin.team)")
                    return
                }
            }
        }
        #endif
        guard let commands = AdminScript.commands(actions) else {
            write("\(ink.stopped) Not pinned: rv could not build the admin step safely")
            return
        }
        // The macOS dialog names exactly what gets trusted: each role, its
        // signing identifier and path (security review S2).
        var named: [String] = []
        for case .repin(let repin) in actions {
            named += repin.binaries.map { "\($0.identifier) at \($0.path)" }
        }
        let words = actions.map(\.step).joined(separator: "; ")
            + (named.isEmpty ? "" : " (" + named.joined(separator: ", ") + ")")
        let started = ContinuousClock.now
        let spinner = InkSpinner.start("Waiting for your password…", palette: palette)
        let outcome = AdminScript.run(AdminScript.appleScript(commands, prompt: "rv wants to: \(words)."))
        spinner.stop()
        switch outcome {
        case .done:
            for action in actions {
                if case .repin(let repin) = action {
                    write("  " + ink.doneLine("Pinned \(repin.components) to \(repin.signer)", seconds: elapsed(since: started)))
                }
            }
        case .cancelled:
            write("  \(ink.stopped) Nothing was pinned: the password prompt was cancelled")
        case .failed(let why):
            write("  \(ink.stopped) Nothing was pinned: \(why)")
        }
    }
}

/// The trash's lifetime in days, as the fix line says it.
enum BoxTidyDays {
    #if os(macOS) || os(Linux)
    static let days = BoxTidy.trashDays
    #else
    static let days = 7
    #endif
}
