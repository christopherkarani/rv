import ArgumentParser
import Foundation
import RVDomain
import RVPolicy
import RVPresentation
import RVTheme
#if os(macOS) || os(Linux)
import RVIsolation
#endif

/// Box helpers from an older rv that are still running (2026-12-11: rv's
/// binaries were replaced under a running `rv-workspace-host`, code
/// signing refused it, and every box start read as a bad trust pin).
/// The one shell `rv doctor` and a refused `rv box` / `rv claude` start
/// share: the scan, how doctor shows it, and the stop after a yes.
enum BoxHelperFix {
    /// This user's running helpers. Not applicable off macOS.
    static func scan() -> BoxHelperScan {
        #if os(macOS)
        BoxHelperProbe.scan()
        #else
        .notApplicable
        #endif
    }

    /// Project micro-VMs still on, each by its folder.
    static func vmsOn(home: String?) -> [DoctorVMOn] {
        #if os(macOS)
        vmsOn(BoxHelperProbe.vmHolds() ?? [], home: home)
        #else
        []
        #endif
    }

    /// Boxes in `projects` (each once) still running an agent whose window
    /// is gone: a seat in the box's roster that no live rv claims
    /// (`BoxCommand.busyBox`'s check). A seat stepped away from on
    /// purpose (`detached`) is not one.
    static func windowless(home: HomeDirectory, projects: [String]) -> [DoctorWindowlessBox] {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let notes = BoxRunNotes(configDirectory: configDirectory).live()
        var seen: Set<String> = []
        return projects.compactMap { project in
            guard seen.insert(project).inserted,
                  let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: project)
            else { return nil }
            let agents = agentsWithoutWindow(
                seats: roster.seats.filter { $0.detached == false }.map(\.agent),
                live: notes.filter { $0.project == project }.map(\.agent))
            guard agents.isEmpty == false else { return nil }
            let place = place(project, home: home.rawValue)
            let inHome = place != DisplayedText.field(project) && place != "~"
            return DoctorWindowlessBox(
                place: place, path: inHome ? "~/" + place : DisplayedText.field(project), agents: agents)
        }
    }

    /// Each seated agent that no live run claims, one claim per seat.
    static func agentsWithoutWindow(seats: [String], live: [String]) -> [String] {
        var claimed = live
        var windowless: [String] = []
        for agent in seats {
            if let index = claimed.firstIndex(of: agent) { claimed.remove(at: index) } else { windowless.append(agent) }
        }
        return windowless
    }

    static func vmsOn(
        _ holds: [BoxVMHold], home: String?, now: Date = Date(), calendar: Calendar = .current
    ) -> [DoctorVMOn] {
        holds.compactMap { hold in
            guard let workspace = hold.workspace else { return nil }
            let place = place(workspace, home: home)
            let inHome = place != DisplayedText.field(workspace) && place != "~"
            return DoctorVMOn(
                place: place, path: inHome ? "~/" + place : DisplayedText.field(workspace), memoryMiB: hold.memoryMiB,
                pid: hold.pid, workspace: workspace, empty: hold.empty == true,
                since: hold.startSeconds.map { onSince(Date(timeIntervalSince1970: TimeInterval($0)), now: now, calendar: calendar) },
                olderRv: hold.olderRv == true)
        }
    }

    /// The scan as doctor shows it: places home-relative, and the day a
    /// helper started when that is not today.
    static func view(
        _ scan: BoxHelperScan, home: String?, now: Date, calendar: Calendar = .current
    ) -> DoctorBoxHelpersView {
        switch scan {
        case .notApplicable:
            return .notApplicable
        case .unavailable:
            return .unknown("rv could not list this user's processes")
        case .scanned(let helpers, let unreadable):
            return .checked(helpers.map { facts in
                DoctorBoxHelper(
                    facts: facts,
                    place: facts.workspace.map { place($0, home: home) },
                    since: since(facts, now: now, calendar: calendar))
            }, unreadable: unreadable)
        }
    }

    /// `/Users/c/rv_test` under home `/Users/c` → `rv_test`; outside home
    /// the path itself. Control characters are made visible.
    static func place(_ workspace: String, home: String?) -> String {
        var shown = workspace
        if let home, home.count > 1 {
            let prefix = home.hasSuffix("/") ? home : home + "/"
            if workspace.hasPrefix(prefix), workspace.count > prefix.count {
                shown = String(workspace.dropFirst(prefix.count))
            } else if workspace == home || workspace == prefix {
                shown = "~"
            }
        }
        return DisplayedText.field(shown)
    }

    /// `9 Dec` when the helper started on another day than `now`.
    static func since(_ facts: BoxHelperFacts, now: Date, calendar: Calendar) -> String? {
        day(Date(timeIntervalSince1970: TimeInterval(facts.startSeconds)), now: now, calendar: calendar)
    }

    /// `03:11` today, `18 Dec 21:50` on another day.
    static func onSince(_ date: Date, now: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(date, inSameDayAs: now) ? "HH:mm" : "d MMM HH:mm"
        return formatter.string(from: date)
    }

    /// `9 Dec` when `date` is on another day than `now`.
    static func day(_ date: Date, now: Date, calendar: Calendar) -> String? {
        guard calendar.isDate(date, inSameDayAs: now) == false else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "d MMM"
        return formatter.string(from: date)
    }

    /// The lines after a stop: `✓ Stopped 2 old box helpers · rv_test's
    /// files kept [0.6s]`, and one line for each helper that is still
    /// running or was left alone.
    static func resultLines(
        _ report: BoxHelperStopReport, helpers: [DoctorBoxHelper], seconds: Double, ink: Ink, closing: Bool = false
    ) -> [String] {
        let gone = Set(report.stopped + report.alreadyGone)
        let ended = helpers.filter { gone.contains($0.pid) }
        var lines: [String] = []
        if ended.isEmpty == false {
            let text = closing
                ? BoxHelperWords.closed(ended) : BoxHelperWords.stopped(ended.count, places: ended.compactMap(\.place))
            lines.append(ink.doneLine(text, seconds: seconds))
        }
        for helper in helpers where report.failed.contains(helper.pid) {
            lines.append("\(ink.stopped) \(helper.label) is still running")
            lines.append("  " + ink.detail("stop it by hand: ") + ink.command("kill -9 \(helper.pid)"))
        }
        for helper in helpers where report.skipped.contains(helper.pid) {
            lines.append("\(ink.watched) \(helper.label) changed since rv looked, so rv left it alone")
        }
        return lines
    }

    /// A box start that read as untrusted while `stale` helpers from an
    /// older rv run. At a terminal a person is at (no agent, not CI), with
    /// every one of them stoppable: one line why, `Stop them and start
    /// Claude? [Y/n]`, and on yes the stop. True when every one is gone:
    /// the caller retries the start once. False, having printed nothing,
    /// when it may not ask: the caller prints the refusal and `rv doctor`.
    /// A no, or a stop that left one running, ends the command here.
    static func offerStop(_ stale: [DoctorBoxHelper], agent: String?, palette: Palette) throws -> Bool {
        guard stale.isEmpty == false, stale.allSatisfy(\.facts.isBatchStoppable),
              Doctor.mayAsk(environment: CLIProcess.environment())
        else { return false }
        var refusal = BoxStartFailure.staleHelperRefusal(stale.count)
        refusal.fix = nil
        CommandContext.writeStderr(BoxInk.paint(refusal.text, palette: palette))
        CommandContext.writeStderr(BoxStartFailure.stopQuestion(count: stale.count, agent: agent))
        guard DoctorRepair.accepts(readLine()) else {
            CommandContext.writeStderr(BoxInk.paint("  \(CommandVocabulary.Glyph.next.rawValue) \(BoxStartFailure.doctor)\n", palette: palette))
            throw ExitCode(1)
        }
        guard stop(stale, palette: palette) else { throw ExitCode(1) }
        return true
    }

    /// Stops `helpers` (SIGTERM, then SIGKILL if one lingers) under a
    /// spinner and prints the result. True when every one is gone. Never
    /// deletes a file. Only after the person's yes, at a terminal.
    /// `closing`: that yes was to closing their boxes, agents and all
    /// (`BoxHelperStopper.mayStop`).
    static func stop(_ helpers: [DoctorBoxHelper], palette: Palette, closing: Bool = false) -> Bool {
        #if os(macOS)
        let clock = ContinuousClock()
        let started = clock.now
        let words = closing
            ? BoxHelperWords.closing(helpers)
            : "Stopping \(helpers.count == 1 ? "1 old box helper" : "\(helpers.count) old box helpers")"
        let spinner = InkSpinner.start(words + "…", palette: palette)
        let report = BoxHelperProbe.stopper().stop(helpers.map(\.facts), closing: closing)
        spinner.stop()
        let elapsed = started.duration(to: clock.now).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let lines = resultLines(report, helpers: helpers, seconds: seconds, ink: Ink(palette), closing: closing)
        // The mockup indents the lines a yes to closing produced.
        let indent = closing ? "  " : ""
        CommandContext.writeStderr(lines.map { indent + $0 + "\n" }.joined())
        return report.allGone
        #else
        return false
        #endif
    }

    /// A folder path compared by where it really is.
    static func canonical(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Turns off each box VM after the yes (`BoxHelperProbe.stopHold`);
    /// one ✓ line for those that ended, one ✕ line for the rest.
    static func stopVMs(_ vms: [DoctorVMOn], palette: Palette, indent: String = "", askedPerson: Bool = false) {
        guard vms.isEmpty == false else { return }
        #if os(macOS)
        let ink = Ink(palette)
        let started = ContinuousClock.now
        let spinner = InkSpinner.start(
            vms.count == 1 ? "Turning off 1 box VM…" : "Turning off \(vms.count) box VMs…", palette: palette)
        // A yes without a seat list: the box log is read again first, so a
        // run that never finished is never stopped behind the question.
        // A run there that never finished since the check (a box started
        // and crashed while the question waited) keeps its VM too.
        let logWhole = askedPerson == false || WorkspaceHosts.lifecycleLogReadable()
        let runs = askedPerson ? Set(WorkspaceHosts.leftovers().map { canonical($0.project) }) : []
        let stopped = logWhole
            ? vms.filter { vm in
                runs.contains(canonical(vm.workspace)) == false
                    && BoxHelperProbe.stopHold(pid: vm.pid, workspace: vm.workspace, askedPerson: askedPerson)
            }
            : []
        spinner.stop()
        let parts = started.duration(to: .now).components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        var lines: [String] = []
        if stopped.isEmpty == false {
            let mib = stopped.compactMap(\.memoryMiB).reduce(0, +)
            let what = stopped.count == 1 ? "Turned off \(stopped[0].place)'s box VM" : "Turned off \(stopped.count) box VMs"
            lines.append(ink.doneLine(
                what + ink.detail(" · files kept" + (mib > 0 ? ", up to \(DoctorMemoryWords.memory(mib)) back" : "")),
                seconds: seconds))
        }
        let left = vms.filter { vm in stopped.contains(vm) == false }
        if left.isEmpty == false {
            lines.append("\(ink.stopped) \(BoxHelperWords.list(left.map(\.place))) still on: rv couldn't turn \(left.count == 1 ? "it" : "them") off\n  "
                + ink.detail("see: ") + ink.command("rv doctor --details"))
        }
        CommandContext.writeStderr(lines.map { indent + $0 + "\n" }.joined())
        #endif
    }
}
