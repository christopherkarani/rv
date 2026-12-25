import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The imperative shell of `rv box close`: reads the boxes, asks (the
/// picker, or once for a running agent), then closes each one at once,
/// a live row apiece, folded into one summary.
enum BoxCloseRun {
    /// The boxes `--all` closes. Not one another window is starting: nobody
    /// is in it yet to ask about, and closing it kills that start. A start
    /// that got stuck still goes; blocked and recovering are rv doctor's.
    static func closedByAll(_ boxes: [BoxListing], now: Date) -> [BoxListing] {
        boxes.filter {
            switch BoxListRender.kind($0, now: now) {
            case .working, .idle, .unfinished, .stuck, .vmOnly: true
            case .starting, .recovering, .blocked: false
            }
        }
    }

    /// `◐ ~/app is starting now · it stays on · rv box close ~/app closes it`.
    static func startingKept(_ boxes: [BoxListing], home: String?, now: Date, ink: Ink) -> [String] {
        boxes.filter { BoxListRender.kind($0, now: now) == .starting }.map {
            "\(ink.watched) \(BoxCloseRender.place($0, home: home)) is starting now" + ink.detail(" · it stays on · ")
                + ink.command("rv box close " + BoxPlan.shellPath($0.project, home: home)) + ink.detail(" closes it")
        }
    }

    static func run(_ request: BoxCloseRequest) throws {
        try BoxRun.require(.landing)
        guard let homeDirectory = BoxRun.passwdHome(), let configDirectory = BoxEnd.configDirectory() else {
            try BoxRun.refuse(BoxPlan.noHome)
        }
        let home = BoxRun.canonical(homeDirectory.rawValue)
        let ink = Ink(BoxEnd.palette)
        let now = Date()
        let boxes = BoxRun.listings(home: homeDirectory)
        let picked: [BoxListing]
        switch request {
        case .pick:
            let choices = BoxCloseRender.choices(boxes, home: home, now: now)
            guard choices.isEmpty == false else {
                BoxEnd.write(BoxInk.paint(BoxListRender.text([], home: home, ink: ink), palette: BoxEnd.palette))
                return
            }
            guard BoxEnd.atTerminal else {
                BoxEnd.write(BoxInk.paint(BoxListRender.text(boxes, home: home, now: now, ink: ink), palette: BoxEnd.palette))
                BoxEnd.write(BoxCloseRender.sayWhich(ink: ink))
                throw ExitCode(1)
            }
            guard let chosen = pick(BoxClosePick(choices: choices), ink: ink) else {
                BoxEnd.write("  " + ink.detail("nothing closed") + "\n")
                return
            }
            picked = chosen
        case .all:
            picked = closedByAll(boxes, now: now)
            let starting = startingKept(boxes, home: home, now: now, ink: ink)
            starting.forEach { BoxEnd.write($0 + "\n") }
            guard picked.isEmpty == false else {
                if starting.isEmpty { BoxEnd.write("\(ink.done) No box is on.\n") }
                return
            }
            guard try confirm(picked, now: now, configDirectory: configDirectory, ink: ink, again: "rv box close --all")
            else { return }
        case .folder(let typed):
            let folder = resolve(typed, home: homeDirectory.rawValue)
            guard let box = boxes.first(where: { same($0.project, folder) }) else {
                BoxEnd.write(BoxCloseRender.noBoxAt(BoxPlan.displayPath(folder, home: home), ink: ink))
                throw ExitCode(1)
            }
            let kind = BoxListRender.kind(box, now: now)
            guard kind != .blocked, kind != .recovering else {
                BoxEnd.write(BoxCloseRender.notClosable(BoxPlan.displayPath(box.project, home: home), kind: kind, ink: ink))
                throw ExitCode(1)
            }
            guard try confirm([box], now: now, configDirectory: configDirectory, ink: ink,
                              again: "rv box close " + BoxPlan.shellPath(box.project, home: home))
            else { return }
            picked = [box]
        }
        let kept = boxes.filter { box in
            BoxListRender.kind(box, now: now) == .working && picked.contains { $0.project == box.project } == false
        }.map { BoxCloseRender.place($0, home: home) }
        let failed = closeAll(picked, home: home, now: now, keptRunning: kept, configDirectory: configDirectory, ink: ink)
        if failed { throw ExitCode(1) }
    }

    // MARK: Asking

    /// The picker at the terminal; nil when nothing is to close.
    static func pick(_ start: BoxClosePick, ink: Ink) -> [BoxListing]? {
        var pick = start
        let height = pick.choices.count + 1
        func draw(first: Bool) {
            var out = first ? "" : "\u{1B}[\(height)A"
            for line in BoxCloseRender.picker(pick, ink: ink) { out += "\r\u{1B}[2K" + line + "\n" }
            BoxEnd.write(out)
        }
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
        draw(first: true)
        let step: BoxClosePick.Step = MCPTerminalPicker.withRawInput {
            while true {
                let step = pick.press(readKey())
                if step != .again { return step }
                draw(first: false)
            }
        } ?? .cancel
        // The picker stays as it was answered; the cursor's blue goes.
        pick.cursor = -1
        draw(first: false)
        return step == .close ? pick.pickedBoxes : nil
    }

    /// A box an agent works in ends only after one yes (Enter), and only
    /// at the terminal. True to go on.
    static func confirm(
        _ boxes: [BoxListing], now: Date, configDirectory: URL, ink: Ink, again: String
    ) throws -> Bool {
        let busy = boxes.filter { BoxListRender.kind($0, now: now) == .working }.flatMap { box in
            box.running.isEmpty ? [BoxEndRender.Other(agent: "an agent", place: nil, seconds: nil)] : box.running
        }
        guard busy.isEmpty == false else { return true }
        guard BoxEnd.atTerminal else {
            BoxEnd.write(ink.detail("an agent is still working; close it from your terminal: ") + ink.command(again) + "\n")
            throw ExitCode(1)
        }
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
        BoxEnd.write(BoxEndRender.endNowQuestion(busy, ink: ink))
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        guard answer.isEmpty || answer == "y" || answer == "yes" else {
            BoxEnd.write(BoxEndRender.kept(ink))
            return false
        }
        return true
    }

    static func readKey() -> BoxClosePick.Key {
        var byte: UInt8 = 0
        guard read(STDIN_FILENO, &byte, 1) == 1 else { return .cancel }
        switch byte {
        case 0x0D, 0x0A: return .enter
        case UInt8(ascii: " "), UInt8(ascii: "x"): return .toggle
        case UInt8(ascii: "a"): return .all
        case UInt8(ascii: "k"): return .up
        case UInt8(ascii: "j"): return .down
        case UInt8(ascii: "q"), 0x03: return .cancel
        case 0x1B:
            var pending = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 50) == 1 else { return .cancel }
            var rest: [UInt8] = [0, 0]
            guard read(STDIN_FILENO, &rest, 2) == 2, rest[0] == UInt8(ascii: "[") || rest[0] == UInt8(ascii: "O")
            else { return .cancel }
            switch rest[1] {
            case UInt8(ascii: "A"): return .up
            case UInt8(ascii: "B"): return .down
            default: return .other
            }
        default: return .other
        }
    }

    // MARK: Closing

    /// Closes `boxes` side by side, a live row each, then folds the rows
    /// into the summary. True when any is still on.
    static func closeAll(
        _ boxes: [BoxListing], home: String?, now: Date, keptRunning: [String], configDirectory: URL, ink: Ink
    ) -> Bool {
        let tests = boxes.filter { BoxListRender.isTestBox($0, now: now) }
        let named = boxes.filter { BoxListRender.isTestBox($0, now: now) == false }
        let places = named.map { BoxCloseRender.place($0, home: home) }
            + (tests.isEmpty ? [] : [BoxCloseRender.testPlace(tests.count)])
        let width = min(places.map(\.count).max() ?? 0, 40)
        // One row per named box, and one for all the test boxes.
        let jobs: [(place: String, spinning: String, boxes: [BoxListing])] =
            named.map { (BoxCloseRender.place($0, home: home), "Closing " + BoxCloseRender.place($0, home: home), [$0]) }
            + (tests.isEmpty ? [] : [(BoxCloseRender.testPlace(tests.count), "Clearing " + BoxCloseRender.testPlace(tests.count), tests)])
        let line = InkLiveLine.start(jobs[0].spinning, palette: BoxEnd.palette, isTerminal: isatty(STDERR_FILENO) == 1)
        line.mark()
        let running = Locked(Array(jobs.map(\.spinning)))
        line.setRows(jobs.map { InkLiveRow($0.spinning) })
        let results = Locked([(place: String, outcome: BoxCloseRender.Outcome)?](repeating: nil, count: jobs.count))
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            let job = jobs[index]
            let began = DispatchTime.now().uptimeNanoseconds
            var outcome = BoxCloseRender.Outcome.cleared
            var files = 0, memory = 0, stopped: [String] = [], keptWork: [String] = []
            for box in job.boxes {
                switch close(box, now: now, configDirectory: configDirectory) {
                case .landed(let landed, let who, let mebibytes, let kept):
                    keptWork += kept
                    files += landed
                    memory += mebibytes ?? 0
                    stopped += who
                    if case .cleared = outcome { outcome = .landed(files: 0, stopped: [], memoryMiB: nil) }
                case .cleared: break
                case .failed(let why):
                    outcome = .failed(why)
                }
            }
            if case .landed = outcome {
                outcome = .landed(files: files, stopped: stopped, memoryMiB: memory == 0 ? nil : memory, kept: keptWork)
            }
            // A row spins long enough to be seen, never a flash.
            let shown = DispatchTime.now().uptimeNanoseconds - began
            if line.isLive, shown < InkMotion.minimumStepNs {
                usleep(useconds_t((InkMotion.minimumStepNs - shown) / 1_000))
            }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000_000
            results.withLock { $0[index] = (job.place, outcome) }
            let left = running.withLock { rows -> [String] in
                rows.removeAll { $0 == job.spinning }
                return rows
            }
            line.setRows(left.map { InkLiveRow($0) })
            let label = BoxCloseRender.pad(job.place, width) + " "
            switch outcome {
            case .failed(let why):
                line.land(InkLanded(label, why, seconds: seconds, failed: true))
            default:
                line.land(InkLanded(label, BoxCloseRender.doneDetail(outcome) ?? "", seconds: seconds))
            }
        }
        let done = results.value.compactMap { $0 }
        if line.isLive { usleep(useconds_t(BoxStartSteps.listHoldNs / 1_000)) }
        let failures = done.contains { if case .failed = $0.outcome { true } else { false } }
        // A row that stayed on keeps its ✕ line: nothing folds over it, and
        // the summary doesn't say it again.
        if failures {
            let summary = BoxCloseRender.summary(
                done.filter { if case .failed = $0.outcome { false } else { true } }, keptRunning: keptRunning, home: home, ink: ink)
            line.stop()
            FileHandle.standardError.write(Data(
                (summary + "  " + ink.detail("what's still on, and why: ") + ink.command("rv doctor") + "\n").utf8))
        } else {
            let summary = BoxCloseRender.summary(done, keptRunning: keptRunning, home: home, ink: ink)
            line.fold(summary)
        }
        return failures
    }

    /// Closes one box, as its state allows.
    static func close(_ box: BoxListing, now: Date, configDirectory: URL) -> BoxCloseRender.Outcome {
        let outcome = closeBox(box, now: now, configDirectory: configDirectory)
        if case .failed = outcome { return outcome }
        // Its micro-VM goes too, even one an older rv left on.
        let left = (BoxHelperProbe.vmHolds() ?? []).filter { hold in
            guard let workspace = hold.workspace else { return false }
            return BoxCloseRun.same(box.project, BoxRun.canonical(workspace) ?? workspace) || workspace == box.project
        }
        // The list read what the VM really held before anything stopped.
        var freed = 0
        for hold in left {
            guard let workspace = hold.workspace, stopHold(hold, workspace: workspace) else {
                // What landed is said, even with the VM still on.
                if case .landed(let files, _, _, _) = outcome, files > 0 {
                    return .failed("\(BoxDoneRender.count(files, "file")) landed · VM still on")
                }
                if case .landed = outcome { return .failed("landed · VM still on") }
                return .failed("VM still on")
            }
            freed = box.memoryInUseMiB ?? 0
        }
        switch outcome {
        case .landed(let files, let stopped, let memory, let kept):
            return .landed(
                files: files, stopped: stopped, memoryMiB: freed > 0 ? max(memory ?? 0, freed) : memory, kept: kept)
        case .cleared where freed > 0:
            return .landed(files: 0, stopped: [], memoryMiB: freed)
        default:
            return outcome
        }
    }

    /// Doctor's rule first (the hold's own seat list says empty). A hold
    /// from an rv before 19 Dec deletes its list when its last agent
    /// leaves, so for one the person picked by name: no list at all and no
    /// box helper for that folder (every start runs one) reads as empty.
    static func stopHold(_ hold: BoxVMHold, workspace: String) -> Bool {
        // The helper a landing just closed may still be exiting: up to 5 s,
        // before either rule looks for it.
        func noHelper() -> Bool {
            guard case .scanned(let helpers, let unreadable) = BoxHelperProbe.scan(), unreadable == 0 else { return false }
            return helpers.allSatisfy { $0.workspace != nil && $0.workspace != workspace }
        }
        var helperGone = noHelper()
        for _ in 0..<25 where helperGone == false {
            usleep(200_000)
            helperGone = noHelper()
        }
        if BoxHelperProbe.stopHold(pid: hold.pid, workspace: workspace) { return true }
        // Never over a run that never finished: its work may be in that VM.
        switch WorkspaceHosts.inspect(project: workspace) {
        case .absent: break
        default: return false
        }
        // No seat list now: an older hold that deleted it, or one already
        // stopping (shutdown removes it first), whose stop may outlast the
        // 5 s above.
        guard hold.seatListMissing(workspace: workspace), helperGone,
            // Still that hold, right before the signal (never a reused pid).
            BoxHelperProbe.vmHolds()?.contains(where: { $0.pid == hold.pid && $0.workspace == workspace }) == true
        else { return false }
        guard kill(hold.pid, SIGTERM) == 0 else { return errno == ESRCH }
        // A holder gets its own stop limit (30 s) and a little more; one
        // that hangs past it (older holders hung in the VM's stop for good,
        // 19 Dec) is ended, still only while it is that same hold.
        if waitGone(hold.pid, seconds: 35) { return true }
        // Right before the kill, all of it again: the same hold, nobody on
        // its seat list, no helper for the folder (an agent starting now
        // runs one), no run that never finished.
        guard BoxHelperProbe.vmHolds()?.contains(where: { $0.pid == hold.pid && $0.workspace == workspace }) == true,
            hold.seatListMissing(workspace: workspace), noHelper(),
            WorkspaceHosts.inspect(project: workspace) == .absent
        else { return kill(hold.pid, 0) != 0 && errno == ESRCH }
        guard kill(hold.pid, SIGKILL) == 0 else { return errno == ESRCH }
        return waitGone(hold.pid, seconds: 3)
    }

    static func waitGone(_ pid: Int32, seconds: Double) -> Bool {
        for _ in 0..<Int(seconds * 10) {
            if kill(pid, 0) != 0, errno == ESRCH { return true }
            usleep(100_000)
        }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    static func closeBox(_ box: BoxListing, now: Date, configDirectory: URL) -> BoxCloseRender.Outcome {
        switch BoxListRender.kind(box, now: now) {
        case .vmOnly:
            return .cleared
        case .working, .idle:
            return land(box.project, configDirectory: configDirectory)
        case .unfinished:
            return recoverAndLand(box.project, configDirectory: configDirectory)
        case .starting, .stuck:
            return stopStuck(box.project, configDirectory: configDirectory)
        case .recovering, .blocked:
            return .failed("rv doctor")
        }
    }

    private static let landing = Locked(())

    /// An open box: any agent stops, the work lands, the box stops.
    static func land(_ project: String, configDirectory: URL) -> BoxCloseRender.Outcome {
        guard case .live(let endpoint) = WorkspaceHosts.inspect(project: project) else {
            return WorkspaceHosts.inspect(project: project) == .absent
                ? .cleared : .failed("its helper went away · rv box list")
        }
        guard case .success(let client) = WorkspaceClient.connect(endpoint) else {
            return .failed("rv can't reach its helper · rv doctor")
        }
        let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: project)
        // Read before it stops: a stopped VM has nothing left to read.
        let memory = BoxVMMemory.inUse(project: project)
        var stopped: [String] = []
        if BoxEnd.running(client, roster: roster, project: project) > 0 {
            let found = BoxEnd.others(project, client: client, configDirectory: configDirectory, roster: roster)
            guard BoxEnd.stopAgents(client, roster: roster, project: project, configDirectory: configDirectory) else {
                return .failed("an agent did not stop · rv box done there")
            }
            stopped = found.map(\.agent)
        }
        guard let source = BoxHomecomingSource.live(workspace: endpoint.workspace) else {
            return .failed("rv can't find what it started from · rv doctor")
        }
        // One landing at a time on a Mac (`BoxLandingLock`), and each gives up
        // after 30 s: the boxes closed here queue for it instead.
        let landed = landing.withLock { _ in
            BoxEnd.land(
                source: source, workspace: endpoint.workspace, client: client, agent: nil,
                configDirectory: configDirectory, memoryMiB: memory, tokens: nil, askAtTerminal: false, animate: false)
        }
        switch landed.outcome {
        case .landed(let record, _):
            return .landed(files: record.files, stopped: stopped, memoryMiB: memory)
        case .stillRunning(_, let trash):
            return .failed("an agent is still starting · try again"
                + (trash.map { " · set aside: \(DisplayedText.field($0.path))" } ?? ""))
        default:
            // Its own helper may have landed it in the meantime.
            if WorkspaceHosts.inspect(project: project) == .absent {
                return .landed(files: 0, stopped: stopped, memoryMiB: memory)
            }
            return .failed("rv box done there says why")
        }
    }

    /// A box whose helper died: a fresh helper brings it back from its
    /// saved work, then it lands like any other. On Linux that helper lands
    /// none of it, because nobody was there to say it was finished: it keeps
    /// the work, and the outcome says where.
    static func recoverAndLand(_ project: String, configDirectory: URL) -> BoxCloseRender.Outcome {
        guard let host = WorkspaceHostExecutable.currentSibling() else { return .failed("rv's box helper is missing · rv doctor") }
        func kept() -> Set<String> {
            Set(ProjectCopiesLeft.find(configurationDirectory: configDirectory)
                .filter { $0.isKept && $0.project == project }.map(\.path))
        }
        let before = kept()
        switch WorkspaceHosts.ensure(project: project, executable: host, report: { _ in }) {
        case .success:
            let new = kept().subtracting(before).sorted()
            let outcome = land(project, configDirectory: configDirectory)
            guard case .landed(let files, let stopped, let memory, _) = outcome else { return outcome }
            return .landed(files: files, stopped: stopped, memoryMiB: memory, kept: new)
        case .failure: return .failed("rv couldn't bring it back · rv doctor")
        }
    }

    /// A helper that never finished starting: it stops (only if nothing
    /// is attached), then whatever it left lands.
    static func stopStuck(_ project: String, configDirectory: URL) -> BoxCloseRender.Outcome {
        guard case .scanned(let helpers, _) = BoxHelperProbe.scan() else { return .failed("rv can't read its helpers · rv doctor") }
        let canonical = BoxRun.canonical(project) ?? project
        let mine = helpers.filter { helper in
            guard let workspace = helper.workspace else { return false }
            return workspace == project || (BoxRun.canonical(workspace) ?? workspace) == canonical
        }
        guard mine.isEmpty == false else { return .failed("nothing rv started holds it · rv doctor") }
        let report = BoxHelperProbe.stopper().stop(mine, when: BoxHelperStopper.mayClose)
        guard report.allGone else { return .failed("its helper is busy · rv doctor") }
        switch WorkspaceHosts.inspect(project: project) {
        case .absent: return .cleared
        case .orphaned, .staleEndpoint: return recoverAndLand(project, configDirectory: configDirectory)
        default: return .failed("rv doctor")
        }
    }

    // MARK: Folders

    /// `~/x`, `x` or `/abs/x`, as the shell would read it, then realpath.
    static func resolve(_ typed: String, home: String) -> String {
        var path = typed
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
        if path.hasPrefix("/") == false {
            path = FileManager.default.currentDirectoryPath + "/" + path
        }
        return BoxRun.canonical(path) ?? path
    }

    static func same(_ project: String, _ folder: String) -> Bool {
        project == folder || (BoxRun.canonical(project) ?? project) == folder
    }
}
