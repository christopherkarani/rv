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
            "\(ink.watched) \(BoxCloseWords.place(.box($0), home: home)) is starting now" + ink.detail(" · it stays on · ")
                + ink.command("rv box close " + BoxPlan.shellPath($0.project, home: home)) + ink.detail(" closes it")
        }
    }

    #if os(macOS)
    static func run(_ request: BoxCloseRequest) async throws {
        guard let homeDirectory = BoxRun.passwdHome(), let configDirectory = BoxEnd.configDirectory() else {
            try BoxRun.refuse(BoxPlan.noHome)
        }
        let home = BoxRun.canonical(homeDirectory.rawValue)
        let ink = Ink(BoxEnd.palette)
        let now = Date()
        let rows = BoxRows.rows(BoxRun.listings(home: homeDirectory), stranded: BoxRun.strandedNow(), now: now)
        var picked: [BoxRow]
        switch request {
        case .folder(let typed):
            return try await closeFolder(
                resolve(typed, home: homeDirectory.rawValue), rows: rows, home: home, now: now,
                configDirectory: configDirectory, ink: ink)
        case .pick:
            let choices = BoxCloseRender.choices(rows, home: home, now: now)
            guard BoxEnd.atTerminal else {
                BoxEnd.write(BoxListView(rows: rows, home: home, now: now).plain())
                guard choices.isEmpty == false else { return }
                BoxEnd.write(BoxCloseRender.sayWhich(ink: ink))
                throw ExitCode(1)
            }
            guard choices.isEmpty == false else {
                BoxEnd.write(BoxListView(rows: rows, home: home, now: now, columns: InkLiveLine.window().columns, ink: ink).text())
                return
            }
            // Only what rv's own tests left: nothing of the person's to ask about.
            if choices.count == 1, case .leftovers = choices[0].row {
                BoxEnd.write("  \(ink.detail("◉")) \(choices[0].place)  " + ink.detail(choices[0].detail) + "\n\n")
                return try finish(choices[0].row, freeing: false, home: home, now: now, configDirectory: configDirectory, ink: ink)
            }
            guard let chosen = pick(BoxClosePick(choices: choices), ink: ink) else {
                BoxEnd.write("  " + ink.detail("nothing closed") + "\n")
                return
            }
            picked = chosen
        case .all:
            // Not one another window is starting: closing it kills that start.
            picked = rows.filter { BoxCloseRender.canClose($0, now: now) && BoxRows.kind($0, now: now) != .starting }
            let listed = rows.compactMap { row -> BoxListing? in
                if case .box(let box) = row { return box }
                return nil
            }
            let starting = startingKept(listed, home: home, now: now, ink: ink)
            starting.forEach { BoxEnd.write($0 + "\n") }
            guard picked.isEmpty == false else {
                if starting.isEmpty { BoxEnd.write("\(ink.done) No box is on.\n") }
                return
            }
            guard try confirm(picked, now: now, ink: ink, again: "rv box close --all") else { return }
        }
        var freeing = false
        if let question = BoxCloseWords.freeQuestion(picked, home: home, now: now) {
            // Freeing one is the person's yes and Touch ID; the rest closes without it.
            freeing = BoxEnd.atTerminal && yes("  " + question, ink: ink)
            if freeing {
                try await OwnerConfirmation.require(BoxCloseWords.freeSummary(picked, home: home, now: now))
            } else {
                picked.removeAll { BoxRows.kind($0, now: now) == .lostDisk }
                BoxEnd.write("  " + ink.detail("a box that lost its disk needs your yes: rv box close <folder>") + "\n")
            }
        }
        guard picked.isEmpty == false else { return }
        let kept = rows.filter { row in
            BoxRows.kind(row, now: now).isLive && picked.contains { $0.id == row.id } == false
        }.map { BoxCloseWords.place($0, home: home) }
        let failed = closeAll(
            picked, freeing: freeing, home: home, now: now, keptRunning: kept, configDirectory: configDirectory, ink: ink)
        if failed { throw ExitCode(1) }
    }

    /// `rv box close <folder>`, whatever state it is in.
    private static func closeFolder(
        _ folder: String, rows: [BoxRow], home: String?, now: Date, configDirectory: URL, ink: Ink
    ) async throws {
        let shown = BoxPlan.displayPath(folder, home: home)
        guard let row = find(folder, in: rows) else {
            BoxEnd.write(BoxCloseRender.noBoxAt(shown, ink: ink))
            throw ExitCode(1)
        }
        let place = BoxCloseWords.place(row, home: home)
        let again = "rv box close " + BoxPlan.shellPath(folder, home: home)
        var freeing = false
        switch BoxRows.kind(row, now: now) {
        case .unsure:
            BoxEnd.write(BoxCloseWords.leftAlone(place, ink: ink))
            throw ExitCode(1)
        case .recovering:
            BoxEnd.write(BoxCloseRender.recoveringNow(place, ink: ink))
            throw ExitCode(1)
        case .working, .resting:
            guard BoxEnd.atTerminal else {
                BoxEnd.write(ink.detail("an agent is still working; close it from your terminal: ") + ink.command(again) + "\n")
                throw ExitCode(1)
            }
            let who = BoxCloseWords.agents(row)
            let one = if case .box(let box) = row { box.running.count < 2 } else { true }
            BoxEnd.write("\n  \(who) \(one ? "is" : "are") still working in \(place).\n")
            guard yes("End \(one ? "it and bring its" : "them and bring their") work home?", ink: ink) else {
                BoxEnd.write("  " + ink.detail("Nothing closed.") + "\n")
                return
            }
            BoxEnd.write("\n")
        case .lostDisk:
            guard BoxEnd.atTerminal else {
                BoxEnd.write(ink.detail("\(place) lost its disk in a restart; freeing it needs a yes at your terminal: ")
                    + ink.command(again) + "\n")
                throw ExitCode(1)
            }
            let whose = if case .box(let box) = row, let agent = BoxRows.agent(box) { "\(agent)'s" } else { "Its" }
            BoxEnd.write("\n  Its disk went away in a restart. \(place) is as it was\n"
                + "  before that box. \(whose) changes are in a disk image.\n")
            guard yes("Free the folder and keep the image?", ink: ink) else {
                BoxEnd.write("  " + ink.detail("Nothing changed.") + "\n")
                return
            }
            try await OwnerConfirmation.require(BoxCloseWords.freeSummary([row], home: home, now: now), announce: false)
            BoxEnd.write("\n  \(ink.done) Touch ID\n")
            freeing = true
        case .hidden, .starting, .idle, .unfinished, .stuck, .vmOnly, .leftovers: break
        }
        try finish(row, freeing: freeing, home: home, now: now, configDirectory: configDirectory, ink: ink)
    }

    /// The row over `folder`; one folder of the leftovers alone when named.
    static func find(_ folder: String, in rows: [BoxRow]) -> BoxRow? {
        for row in rows {
            if let own = row.folder, same(own, folder) { return row }
            if case .leftovers(let boxes, let mounts) = row {
                let boxes = boxes.filter { same($0.project, folder) }, mounts = mounts.filter { same($0.folder, folder) }
                if boxes.isEmpty == false || mounts.isEmpty == false { return .leftovers(boxes: boxes, mounts: mounts) }
            }
        }
        return nil
    }

    /// Closes one row behind a spinner and says how it came out.
    private static func finish(
        _ row: BoxRow, freeing: Bool, home: String?, now: Date, configDirectory: URL, ink: Ink
    ) throws {
        let spinner = InkSpinner.start(BoxCloseWords.doing(row, home: home, now: now), palette: BoxEnd.palette)
        let outcome = close(row, freeing: freeing, now: now, configDirectory: configDirectory)
        spinner.stop()
        BoxEnd.write(BoxCloseWords.result(row, outcome, home: home, ink: ink))
        if case .failed = outcome { throw ExitCode(1) }
    }

    // MARK: Asking

    /// The picker at the terminal; nil when nothing is to close.
    static func pick(_ start: BoxClosePick, ink: Ink) -> [BoxRow]? {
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
        return step == .close ? pick.pickedRows : nil
    }

    /// A box an agent works in ends only after one yes (Enter), and only
    /// at the terminal. True to go on.
    static func confirm(_ rows: [BoxRow], now: Date, ink: Ink, again: String) throws -> Bool {
        let busy = rows.flatMap { row -> [BoxEndRender.Other] in
            guard case .box(let box) = row, BoxRows.kind(row, now: now).isLive else { return [] }
            return box.running.isEmpty ? [BoxEndRender.Other(agent: "an agent", place: nil, seconds: nil)] : box.running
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

    /// Yes or no on its own line, at the terminal only.
    static func yes(_ question: String, ink: Ink) -> Bool {
        _ = tcflush(STDIN_FILENO, TCIFLUSH)
        let question = question.trimmingCharacters(in: .whitespaces)
        if InkPicker.available(environment: CLIProcess.environment()) {
            return InkChoice(ink: ink, question: question, answers: ["Yes", "no"]).ask() == 0
        }
        BoxEnd.write("  " + question + " " + ink.detail("[Y/n]") + " ")
        let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
        return answer.isEmpty || answer == "y" || answer == "yes"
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

    /// Closes `rows` side by side, a live line each, then folds the lines
    /// into the summary. True when any is still on.
    static func closeAll(
        _ rows: [BoxRow], freeing: Bool, home: String?, now: Date, keptRunning: [String], configDirectory: URL, ink: Ink
    ) -> Bool {
        let jobs = rows.map { row in
            (place: BoxCloseWords.place(row, home: home), spinning: BoxCloseWords.doing(row, home: home, now: now), row: row)
        }
        let width = min(jobs.map(\.place.count).max() ?? 0, 40)
        let line = InkLiveLine.start(jobs[0].spinning, palette: BoxEnd.palette, isTerminal: isatty(STDERR_FILENO) == 1)
        line.mark()
        let running = Locked(Array(jobs.indices))
        line.setRows(jobs.map { InkLiveRow($0.spinning) })
        let results = Locked([(place: String, outcome: BoxCloseRender.Outcome)?](repeating: nil, count: jobs.count))
        DispatchQueue.concurrentPerform(iterations: jobs.count) { index in
            let job = jobs[index]
            let began = DispatchTime.now().uptimeNanoseconds
            let outcome = close(job.row, freeing: freeing, now: now, configDirectory: configDirectory)
            // A row spins long enough to be seen, never a flash.
            let shown = DispatchTime.now().uptimeNanoseconds - began
            if line.isLive, shown < InkMotion.minimumStepNs {
                usleep(useconds_t((InkMotion.minimumStepNs - shown) / 1_000))
            }
            let seconds = Double(DispatchTime.now().uptimeNanoseconds - began) / 1_000_000_000
            results.withLock { $0[index] = (job.place, outcome) }
            let left = running.withLock { indexes -> [Int] in
                indexes.removeAll { $0 == index }
                return indexes
            }
            line.setRows(left.map { InkLiveRow(jobs[$0].spinning) })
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
                done.filter { if case .failed = $0.outcome { false } else { true } }, keptRunning: keptRunning, ink: ink)
            line.stop()
            FileHandle.standardError.write(Data(
                (summary + "  " + ink.detail("what's still on, and why: ") + ink.command("rv doctor") + "\n").utf8))
        } else {
            let summary = BoxCloseRender.summary(done, keptRunning: keptRunning, ink: ink)
            line.fold(summary)
        }
        return failures
    }

    /// Closes whatever the row is about. `freeing` says the person said yes,
    /// and the owner check passed, to give up on a lost disk.
    static func close(_ row: BoxRow, freeing: Bool, now: Date, configDirectory: URL) -> BoxCloseRender.Outcome {
        switch row {
        case .hidden(let mount): return uncover(mount)
        case .leftovers(let boxes, let mounts): return clear(boxes, mounts, now: now, configDirectory: configDirectory)
        case .box(let box):
            switch BoxRows.kind(row, now: now) {
            case .unsure: return .failed(BoxCloseWords.unsure + " · rv doctor")
            case .lostDisk: return freeing ? free(box.project) : .failed("it needs your yes at your terminal")
            default: return close(box, now: now, configDirectory: configDirectory)
            }
        }
    }

    /// The person's files behind a dead box's disk: the disk comes off
    /// only when nobody is inside it, and the files go back.
    private static func uncover(_ mount: StrandedBoxMount) -> BoxCloseRender.Outcome {
        let busy = "something is still open in it. Close that window, then try again"
        switch WorkspaceHosts.putBack(project: mount.folder) {
        case .putBack: return .putBack
        case .inUse: return .failed(busy)
        case .failed: return .failed("rv couldn't take the disk off · rv doctor")
        case .unclaimed:
            // No record says where files went, so none were moved: the
            // folder under the disk is all there is.
            guard WorkspaceHosts.isMountIdle(project: mount.folder) else { return .failed(busy) }
            return BoxTidyRun.detach(mount.device) ? .uncovered : .failed(busy)
        }
    }

    /// The box's disk is gone: its folder is the person's again.
    private static func free(_ project: String) -> BoxCloseRender.Outcome {
        switch WorkspaceHosts.abandon(project: project) {
        case .abandoned(let report): .freed(image: report.retainedImage)
        case .refused(.live): .failed("a box runs there now · rv box list")
        case .refused, .failed: .failed("rv couldn't free it, nothing changed · rv doctor")
        }
    }

    /// What rv's own tests left: helpers and VMs stop, then each folder and
    /// its disk goes to rv's 7-day trash.
    static func clear(
        _ boxes: [BoxListing], _ mounts: [StrandedBoxMount], now: Date, configDirectory: URL
    ) -> BoxCloseRender.Outcome {
        let trash = BoxTrash(configDirectory: configDirectory)
        let folders = Set(boxes.map(\.project) + mounts.map(\.folder)).sorted()
        var cleared = 0, busy = 0
        for folder in folders {
            if let box = boxes.first(where: { $0.project == folder }) {
                if BoxListRender.kind(box, now: now) == .stuck, stopHelpers(folder) != nil { busy += 1; continue }
                let holds = (BoxHelperProbe.vmHolds() ?? []).filter { box.holds.contains($0.pid) }
                let stopped = holds.allSatisfy { hold in
                    guard let workspace = hold.workspace else { return false }
                    return stopHold(hold, workspace: workspace)
                }
                if stopped == false { busy += 1; continue }
            }
            switch WorkspaceHosts.clearTestFolder(project: folder, trash: trash, now: now, detach: BoxTidyRun.detach) {
            case .cleared: cleared += 1
            case .inUse: busy += 1
            case .failed: break
            }
        }
        if cleared == folders.count { return .tidied(cleared) }
        let why = busy > 0 ? "a test still uses the rest" : "rv couldn't move the rest · rv doctor"
        return .failed(cleared == 0 ? (busy > 0 ? "a test still uses them" : "rv couldn't move them · rv doctor")
            : "\(cleared) of \(folders.count) cleared · \(why)")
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
                if case .landed(let files, _, _) = outcome, files > 0 {
                    return .failed("\(BoxDoneRender.count(files, "file")) landed · VM still on")
                }
                if case .landed = outcome { return .failed("landed · VM still on") }
                return .failed("VM still on")
            }
            freed = box.memoryInUseMiB ?? 0
        }
        switch outcome {
        case .landed(let files, let stopped, let memory):
            return .landed(files: files, stopped: stopped, memoryMiB: freed > 0 ? max(memory ?? 0, freed) : memory)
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
                source: source, workspace: endpoint.workspace, boxRoot: endpoint.canonicalPath, client: client, agent: nil,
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
    /// saved work, then it lands like any other.
    static func recoverAndLand(_ project: String, configDirectory: URL) -> BoxCloseRender.Outcome {
        guard let host = WorkspaceHostExecutable.currentSibling() else { return .failed("rv's box helper is missing · rv doctor") }
        switch WorkspaceHosts.ensure(project: project, executable: host, report: { _ in }) {
        case .success: return land(project, configDirectory: configDirectory)
        case .failure: return .failed("rv couldn't bring it back · rv doctor")
        }
    }

    /// A helper that never finished starting: it stops (only if nothing
    /// is attached), then whatever it left lands.
    static func stopStuck(_ project: String, configDirectory: URL) -> BoxCloseRender.Outcome {
        if let why = stopHelpers(project) { return .failed(why) }
        switch WorkspaceHosts.inspect(project: project) {
        case .absent: return .cleared
        case .orphaned, .staleEndpoint: return recoverAndLand(project, configDirectory: configDirectory)
        default: return .failed("rv doctor")
        }
    }

    /// Stops the helpers over `project` when nothing is attached; why not,
    /// when one stays.
    private static func stopHelpers(_ project: String) -> String? {
        guard case .scanned(let helpers, _) = BoxHelperProbe.scan() else { return "rv can't read its helpers · rv doctor" }
        let canonical = BoxRun.canonical(project) ?? project
        let mine = helpers.filter { helper in
            guard let workspace = helper.workspace else { return false }
            return workspace == project || (BoxRun.canonical(workspace) ?? workspace) == canonical
        }
        guard mine.isEmpty == false else { return "nothing rv started holds it · rv doctor" }
        let report = BoxHelperProbe.stopper().stop(mine, when: BoxHelperStopper.mayClose)
        return report.allGone ? nil : "its helper is busy · rv doctor"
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
    #else
    static func run(_ request: BoxCloseRequest) async throws { try BoxRun.refuse(BoxPlan.linuxHostRefusal) }
    #endif
}
