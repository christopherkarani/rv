#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVAnalytics
import RVDomain
import RVHistory
import RVIsolation
import RVPolicy
import RVPresentation
import RVSecrets
import RVService
import RVTheme

/// What `perform` did, with what was there before it, so the screen can say
/// what changed.
struct SetupPerformed {
    var report: SetupReport
    var before: HostAdapterInstallationSnapshot
    /// Setup moved a stored watch mode to the one posture
    /// (`SetupRun.retireWatchMode`).
    var retiredWatchMode = false
}

extension SetupRun {
    /// `rv setup` for a person (and for install.sh): the rv ink screen,
    /// painted while setup runs. `startedAt` is install.sh's start
    /// (`RV_INSTALL_STARTED_AT`), so the verdict's time is the install's.
    static func prettySetup(
        _ env: SetupEnvironment,
        palette: Palette,
        kind: SetupCeremonyKind,
        force: Bool,
        guardRequest: SetupGuardRequest,
        animate: Bool,
        write: (@Sendable (String) -> Void)?,
        startedAt: Date?
    ) -> SetupOutcome {
        let began = Date()
        var env = env
        if case .upgrade = kind {
            // Only the new rvd's answer counts after an upgrade.
            env.serviceAnswers = env.currentRvdAnswers
        }
        let story = SetupStory(kind)
        let layout = OwnedPaths(home: env.home)
        let files = FileOps(fileManager: env.fileManager)
        let recorded = GuardedAgents.read(layout: layout, files: files)?.hosts
        let hookFiles = SetupFindings.hookFiles(layout: layout, files: files)
        let streams = write != nil
        // Motion only for a person at a terminal (`InkMotion.allowed`): the
        // caller says stdout is one; CI, RV_NO_MOTION and a dumb TERM say no.
        let moves = animate && streams && InkMotion.allowed(environment: CLIProcess.environment(), isTerminal: true)
        var steps = InkSteps(palette: palette, animate: moves, write: write ?? { _ in })
        if moves {
            steps.columns = terminalColumns(isTerminal: true)
            steps.screenRows = terminalRows(isTerminal: true)
        } else if streams, isatty(STDOUT_FILENO) == 1 {
            // No motion, but a terminal still has a width lines must fit.
            steps.columns = terminalColumns(isTerminal: true)
        }
        // install.sh drew the bold header (B13): its steps indent two, so
        // rv's do too, in a pipe as on a terminal.
        var installPainted: InstallPainted? = nil
        switch story {
        case .fresh:
            installPainted = InstallPainted.fromEnvironment(CLIProcess.environment(), columns: steps.columns)
        case .upgrade(let from):
            // An upgrade's header: ` rv   upgrade  0.3.0 → 0.3.3`.
            if var painted = InstallPainted.fromEnvironment(CLIProcess.environment(), columns: steps.columns) {
                painted.word = "upgrade"
                if let from { painted.note = "\(from) → \(ProductVersion.semver)" }
                installPainted = painted
            }
        case .repair, .check:
            break
        }
        if installPainted != nil { steps.margin = "  " }
        var screen = SetupScreen(steps: steps, story: story, version: ProductVersion.semver)
        screen.fromInstaller = installPainted != nil
        screen.installSteps = installPainted?.priorSteps ?? 0
        screen.changedAnswers = installPainted?.changed ?? 0
        // A plain uninstall kept the data and left a note: coming back (B12).
        if story == .fresh { screen.returning = LeftNote.read(configDirectory: layout.configDirectory) }
        if moves { screen.painted = installPainted }
        let tail = env.rvdLogTail
        screen.rvdSaid = tail

        let performed: SetupPerformed
        do {
            performed = try perform(env, force: force, guardRequest: guardRequest, phases: &screen)
        } catch {
            screen.failed()
            let shown = streams ? "" : screen.steps.transcript
            if error.rvdDidNotAnswer {
                // The screen said it all; install.sh rolls an upgrade back on 75.
                return SetupOutcome(stdout: shown, exitCode: EX_TEMPFAIL, emitted: streams)
            }
            let output = setupFailureOutput(error, command: .setup)
            return SetupOutcome(stdout: shown, stderr: output.stderr, exitCode: output.exitCode, emitted: streams)
        }

        let report = performed.report
        var findings = SetupFindings.make(
            before: performed.before, report: report, recorded: recorded, story: story, layout: layout,
            hookFiles: hookFiles, now: Date())
        let hookFilesAfter = SetupFindings.hookFiles(layout: layout, files: files)
        findings.changedOnDisk = findings.wrote.filter { host in
            performed.before.state(for: host) != .wired || hookFiles[host] != hookFilesAfter[host]
        }
        let summary: String? = if case .upgrade = story {
            SetupSummary.line(agents: findings.guarded.count, layout: layout, files: files, now: Date())
        } else {
            nil
        }
        var exitCode: Int32 = report.unwiredForMissingInterpreter.isEmpty ? 0 : EX_UNAVAILABLE
        let watchModeGone = performed.retiredWatchMode || guardRequest == .observe
        if screen.agentsFound(findings, summary: summary) {
            if watchModeGone { screen.watchModeGone() }
            if env.observing.everything { screen.stillObserving() }
        } else {
            var proven = true
            if story.runsTestStop, let proof = env.proof {
                proven = screen.testStop(
                    observing: env.observing.isMachineWide, proof)
            }
            let analyticsPaths = AnalyticsPaths(configDirectory: URL(fileURLWithPath: layout.configDirectory, isDirectory: true))
            screen.analyticsNote = (story == .fresh || screen.fromInstaller)
                && AnalyticsNotice.setupNoteDue(paths: analyticsPaths, environment: CLIProcess.environment())
            if proven, story == .fresh {
                // Fresh install (bold pass): the proof folds into the
                // verdict, then what was found, the promise, one next step.
                screen.freshVerdict(findings)
                if watchModeGone { screen.watchModeGone() }
                if env.observing.everything { screen.stillObserving() }
                if let parts = InstallBoxParts.fromEnvironment(CLIProcess.environment()) {
                    screen.boxParts(parts)
                }
                let painted = screen.painted ?? InstallPainted.fromEnvironment(CLIProcess.environment(), columns: 0)
                InstallRecord.add(nil, configDirectory: layout.configDirectory)
                if screen.returning != nil { LeftNote.remove(configDirectory: layout.configDirectory) }
                screen.freshEnd(
                    found: env.found(), things: env.takeBackCount(), newTab: painted?.pathAdded ?? false,
                    findings: findings)
            } else if proven, case .upgrade = story, screen.fromInstaller {
                // Upgrade (bold pass B13): install.sh's steps and rv's fold
                // into one verdict; the one next step is the way back.
                screen.upgradeVerdict(findings, summary: summary)
                if watchModeGone { screen.watchModeGone() }
                screen.analyticsNoteLine()
                screen.after(findings)
            } else if proven {
                screen.verdict(findings, seconds: Date().timeIntervalSince(startedAt ?? began))
                if watchModeGone { screen.watchModeGone() }
                if env.observing.everything { screen.stillObserving() }
                screen.after(findings)
            } else {
                exitCode = EX_SOFTWARE
            }
            if screen.analyticsNoteShown { AnalyticsNotice.markShown(paths: analyticsPaths) }
        }
        GuardedAgents.write(findings.wired, layout: layout, files: files)

        let observing = env.observing.isMachineWide
        let direct = report.serviceStartedDirectly
            ? DirectRvd.notice(command: "setup", rvPath: env.rvPath, rvdPath: env.rvdPath, observing: observing)
            : ""
        let refusals = report.unwiredForMissingInterpreter.keys.sorted().map { interpreter in
            AdapterRuntime.setupRefusal(
                hosts: report.unwiredForMissingInterpreter[interpreter] ?? [], interpreter: interpreter)
        }
        let notes = serviceWarning(report, observing: observing)
            + direct
            + agentSkillWarning(report)
            + judgeWarning(report, env: env)
            + refusals.joined()
        return SetupOutcome(
            stdout: streams ? "" : screen.steps.transcript,
            stderr: SetupNotes.watched(notes, ink: Ink(palette)),
            exitCode: exitCode,
            emitted: streams
        )
    }

    /// `RV_FROM_INSTALL=rollback`: the old version put back by install.sh,
    /// whose stdout is discarded. Setup just runs; the exit code says
    /// whether the old rvd answers.
    static func quietSetup(_ env: SetupEnvironment, force: Bool, guardRequest: SetupGuardRequest) -> SetupOutcome {
        var quiet = QuietSetupPhases()
        do {
            let performed = try perform(env, force: force, guardRequest: guardRequest, phases: &quiet)
            let guarded = HookHost.setupSlotOrder.filter { performed.report.slots.kind(for: $0) == .wired }
            GuardedAgents.write(
                Set(guarded), layout: OwnedPaths(home: env.home), files: FileOps(fileManager: env.fileManager))
            return SetupOutcome(stdout: "", exitCode: 0)
        } catch {
            let output = setupFailureOutput(error, command: .setup)
            return SetupOutcome(stdout: "", stderr: output.stderr, exitCode: setupExitCode(error, output.exitCode))
        }
    }
}

/// setup's stderr notes (watch mode gone, judge, skills, service, missing
/// interpreters) in rv ink for a person: `rv setup: …` becomes an amber
/// `◐ …`, `fix: …` a grey line under it. Same words, same stream.
enum SetupNotes {
    static func watched(_ notes: String, ink: Ink) -> String {
        guard notes.isEmpty == false else { return "" }
        var out: [String] = []
        for line in notes.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if line.hasPrefix("rv setup: ") {
                out.append("\(ink.watched) " + line.dropFirst("rv setup: ".count))
            } else if line.hasPrefix("fix: ") {
                out.append("  " + ink.detail(String(line.dropFirst("fix: ".count))))
            } else {
                out.append(line)
            }
        }
        return out.joined(separator: "\n")
    }
}

/// `4 agents · 12 keys · 3 rules · log since 21 Nov` after an upgrade: what
/// carried over, each part only when it counts cheaply and reliably.
enum SetupSummary {
    static func line(agents: Int, layout: OwnedPaths, files: FileOps, now: Date) -> String {
        let config = URL(fileURLWithPath: layout.configDirectory, isDirectory: true)
        var parts = [SetupScreenWords.agents(agents)]
        if case .success(let secrets) = SecretsConfiguration.load(configDirectory: config), secrets.secrets.isEmpty == false {
            parts.append(secrets.secrets.count == 1 ? "1 key" : "\(secrets.secrets.count) keys")
        }
        if case .ok(let entries) = AllowlistStore(baseDirectory: config).loadForValidate(workspacePath: nil) {
            let active = entries.filter { $0.isActive(at: now) }.count
            if active > 0 { parts.append(active == 1 ? "1 rule" : "\(active) rules") }
        }
        if let first = DecisionLog(configDirectory: config).dayFiles().first, let date = day(first) {
            parts.append("log since \(SetupScreenWords.day(date))")
        }
        return parts.joined(separator: " · ")
    }

    /// A decision-log day name (`yyyy-MM-dd`, UTC) as a date.
    static func day(_ name: String) -> Date? {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd"
        return format.date(from: name)
    }
}

/// The last line rvd wrote to its log, for `rvd said: …` when it did not
/// answer: without its timestamp, at most 160 characters. Nil when unreadable.
enum RvdLogTail {
    static func last(path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > 4096 ? end - 4096 : 0
        guard (try? handle.seek(toOffset: start)) != nil, let data = try? handle.readToEnd()
        else { return nil }
        // The window can start inside a character; the last line is whole.
        let text = String(decoding: data, as: UTF8.self)
        guard let line = text.split(separator: "\n").last.map(String.init) else { return nil }
        return clean(line)
    }

    static func clean(_ line: String) -> String? {
        var words = line.split(separator: " ", maxSplits: 1).map(String.init)
        // Log lines start with an ISO 8601 time (`RVDLogFile.line`).
        if words.count == 2, words[0].count >= 20, words[0].contains("T"), words[0].first?.isNumber == true {
            words.removeFirst()
        }
        let trimmed = DisplayedText.field(words.joined(separator: " ")).trimmingCharacters(in: .whitespaces)
        guard trimmed.isEmpty == false else { return nil }
        return trimmed.count > 160 ? String(trimmed.prefix(159)) + "…" : trimmed
    }
}
