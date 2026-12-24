import RVDomain
import RVPresentation
import RVTUI
import RVTheme

/// Why setup left `dev.rv.judge` not running. rvd is installed either way:
/// its judged calls then go to review.
enum JudgeAgentProblem: Equatable, Sendable {
    /// `rv-judge` is not installed beside rvd (at this path).
    case missing(String)
    /// The plist could not be written or launchd refused it.
    case notLoaded
}

struct SetupReport: Equatable, Sendable {
    var slots: SetupSlotSnapshot
    /// Set when the service step was skipped because `rvd` is missing at
    /// this path: hooks are wired but nothing can answer them.
    var serviceSkippedMissingRvd: String?
    /// Detected hosts left unwired because their hook interpreter does not
    /// run, keyed by interpreter. Non-empty fails setup.
    var unwiredForMissingInterpreter: [String: [HookHost]] = [:]
    /// Linux with no systemd user manager: rvd was started unsupervised,
    /// so it will not survive logout or reboot.
    var serviceStartedDirectly = false
    /// Agent skills setup kept (not rv's copy) or could not write. The
    /// hooks are still wired.
    var agentSkillNotes: [AgentSkillNote] = []
    /// macOS: why the judge pool agent is not running, when it is not.
    var judgeAgent: JudgeAgentProblem?
    /// What the agents themselves say about rv's hook (`settleHookUse`).
    var uses: [HookHost: HookUse] = [:]

    init(
        grok: SetupSlotKind,
        pi: SetupSlotKind,
        openCode: SetupSlotKind,
        claude: SetupSlotKind = .skipped,
        openClaw: SetupSlotKind = .skipped,
        hermes: SetupSlotKind = .skipped,
        codex: SetupSlotKind = .skipped,
        cursor: SetupSlotKind = .skipped,
        antigravity: SetupSlotKind = .skipped,
        muse: SetupSlotKind = .skipped,
        wrote: Set<HookHost>
    ) {
        slots = SetupSlotSnapshot(
            grok: grok,
            pi: pi,
            openCode: openCode,
            claude: claude,
            openClaw: openClaw,
            hermes: hermes,
            codex: codex,
            cursor: cursor,
            antigravity: antigravity,
            muse: muse,
            wrote: wrote
        )
    }

    var grok: SetupSlotKind { slots.grok }
    var pi: SetupSlotKind { slots.pi }
    var openCode: SetupSlotKind { slots.openCode }
    var claude: SetupSlotKind { slots.claude }
    var openClaw: SetupSlotKind { slots.openClaw }
    var hermes: SetupSlotKind { slots.hermes }
    var codex: SetupSlotKind { slots.codex }
    var cursor: SetupSlotKind { slots.cursor }
    var antigravity: SetupSlotKind { slots.antigravity }
    var muse: SetupSlotKind { slots.muse }
    var wrote: Set<HookHost> { slots.wrote }
}

struct UninstallReport: Equatable, Sendable {
    var removedHosts: Set<HookHost>
    var occupiedHosts: Set<HookHost>
    var removedLaunchAgent: Bool
    var removedBinaries: Bool
    var removedConfigArtifacts: Bool
    /// `--purge` left some of rv's data behind (named on stderr); the
    /// command exits non-zero, so the robot line must not say complete.
    var incomplete = false

    /// Terminal outcome; single owner of the removed-vs-clean decision.
    var closer: UninstallCloser {
        let removedAnything = removedHosts.isEmpty == false
            || removedLaunchAgent
            || removedBinaries
            || removedConfigArtifacts
        return removedAnything
            ? .removed(hosts: removedHosts, occupied: occupiedHosts)
            : .alreadyClean(occupied: occupiedHosts)
    }
}

enum SetupFormat {
    static func stdout(
        report: SetupReport,
        appearance: CLIAppearance,
        ceremonyKind: SetupCeremonyKind = .setup,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        animate: Bool = false,
        write: ((String) -> Void)? = nil
    ) -> (text: String, emitted: Bool) {
        switch appearance {
        case .robot:
            return (robot(report), false)
        case .pretty(let palette):
            guard let frames = setupCeremonyFrames(report.slots, kind: ceremonyKind) else {
                return ("", false)
            }
            return playCeremony(
                frames: frames,
                palette: palette,
                clock: clock,
                animate: animate,
                write: write
            )
        }
    }

    static func uninstallStdout(
        report: UninstallReport,
        appearance: CLIAppearance,
        clock: any SetupCeremonyClock = ZeroSetupCeremonyClock(),
        animate: Bool = false,
        write: ((String) -> Void)? = nil
    ) -> (text: String, emitted: Bool) {
        switch appearance {
        case .robot:
            return (uninstallRobot(report), false)
        case .pretty(let palette):
            var frames = uninstallCeremonyFrames(report.closer)
            if report.incomplete {
                // The closer would say complete (or clean); stderr says what is left.
                frames = frames.map { frame in
                    var frame = frame
                    if frame.closerLines.isEmpty == false {
                        frame.closerLines = ["Uninstall incomplete; see below"]
                    }
                    return frame
                }
            }
            return playCeremony(
                frames: frames,
                palette: palette,
                clock: clock,
                animate: animate,
                write: write
            )
        }
    }

    private static func playCeremony(
        frames: [SetupCeremonyFrame],
        palette: Palette,
        clock: any SetupCeremonyClock,
        animate: Bool,
        write: ((String) -> Void)?
    ) -> (text: String, emitted: Bool) {
        if animate, let write {
            _ = SetupCeremonyPlayer.play(
                frames: frames,
                palette: palette,
                clock: clock,
                animate: true,
                write: write
            )
            return ("", true)
        }
        let text = SetupCeremonyPlayer.play(
            frames: frames,
            palette: palette,
            clock: ZeroSetupCeremonyClock(),
            animate: false,
            write: { _ in }
        )
        return (text, false)
    }

    private static func robot(_ report: SetupReport) -> String {
        switch report.slots.closer {
        case .quiet:
            ""
        case .hostless:
            setupRobotHostlessLine + "\n"
        case .complete(let skipped):
            ([setupRobotCompleteLine] + skipped.map(\.robotSkipLine)).joined(separator: ", ") + "\n"
        case .skipped(let skipped):
            skipped.map(\.robotSkipLine).joined(separator: ", ") + "\n"
        }
    }

    private static func uninstallRobot(_ report: UninstallReport) -> String {
        if report.incomplete {
            return "Uninstall incomplete; see stderr.\n"
        }
        return switch report.closer {
        case .removed:
            uninstallRobotCompleteLine + "\n"
        case .alreadyClean:
            uninstallRobotAlreadyCleanLine + "\n"
        }
    }
}
