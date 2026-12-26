import ArgumentParser
import Foundation
import RVDomain
import RVIsolation
import RVPolicy
import RVPresentation
import RVTheme
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// The imperative shell of a box's end (approved 19 Dec 2026): the box ends
/// when its last agent exits, its work lands with no question, and a short
/// receipt says what happened. `rv box done` ends it now, asking once when
/// an agent still runs; `rv box done --all` ends every box. The landing
/// itself is ``BoxLanding`` (RVIsolation), shared with the workspace host,
/// which ends a box nobody is at (a closed window).
enum BoxEnd {
    /// The agent session that just ended.
    struct Session {
        var project: String
        var agent: String?
        var startedAt: Date
        /// The micro-VM's memory, given back at the end; nil for the cage.
        var memoryMiB: Int?
        var home: String?
        var resume: ClaudeResumeHint?
        /// The agent's own exit status.
        var exitStatus: Int32 = 0
    }

    /// `rv claude --resume <id>` or `rv codex resume <id>`, when the agent named its session.
    static func resumeCommand(agent: String?, hint: ClaudeResumeHint?) -> String? {
        guard let hint else { return nil }
        if agent == "codex" { return hint.codexSessionID.map(BoxPlan.codexResumeCommand) }
        return BoxPlan.resumeCommand(sessionID: hint.sessionID)
    }

    #if os(macOS)
    // MARK: After the agent

    /// Right after the agent's own session ended in its terminal.
    static func afterAgent(_ session: Session) {
        guard let configDirectory = configDirectory() else { return }
        // A late Ctrl-C (the agent's second one) must not cut the landing
        // and its receipt short; the host would land it anyway, unsaid.
        let previous = signal(SIGINT, SIG_IGN)
        defer { signal(SIGINT, previous) }
        let ink = Ink(palette)
        let resume = resumeCommand(agent: session.agent, hint: session.resume)
        let elapsed = Date().timeIntervalSince(session.startedAt)
        guard case .live(let endpoint) = WorkspaceHosts.inspect(project: session.project),
            case .success(let client) = WorkspaceClient.connect(endpoint)
        else {
            // The host ended it already (another tab, or rv box done).
            write(landedElsewhere(session, configDirectory: configDirectory, resume: resume, ink: ink))
            return
        }
        let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: session.project)
        if let agent = session.agent, roster?.seats.contains(where: { $0.agent == agent && $0.detached }) == true,
            running(client, roster: roster, project: session.project) > 0
        {
            write(BoxEndRender.steppedAway(agent: agent, ink: ink))
            return
        }
        if running(client, roster: roster, project: session.project) > 0 {
            write(BoxEndRender.stillHere(
                agent: session.agent, seconds: elapsed,
                others: others(session.project, client: client, configDirectory: configDirectory, roster: roster),
                resume: resume, ink: ink))
            return
        }
        if WorkspaceHosts.inspect(project: session.project) == .absent {
            // Another tab ended it since rv connected.
            write(landedElsewhere(session, configDirectory: configDirectory, resume: resume, ink: ink))
            return
        }
        // The owner was asked about this box's work and did not say yes: it
        // stays until they bring it home themselves.
        if BoxLandingHold(configDirectory: configDirectory, workspace: endpoint.workspace).isHeld {
            write(BoxDoneRender.keptInBox(ink))
            return
        }
        guard let source = BoxHomecomingSource.live(workspace: endpoint.workspace) else {
            write(BoxDoneRender.noSource)
            return
        }
        let outcome = land(
            source: source, workspace: endpoint.workspace, boxRoot: endpoint.canonicalPath, client: client, agent: session.agent,
            configDirectory: configDirectory, memoryMiB: session.memoryMiB, tokens: session.resume?.tokens,
            askAtTerminal: atTerminal)
        show(outcome.outcome, session: session, folded: outcome.folded, configDirectory: configDirectory,
             resume: resume, ink: ink, elapsed: elapsed, client: client, ports: roster?.openPorts ?? [])
    }

    private static func show(
        _ outcome: BoxLanding.Outcome, session: Session, folded: Bool, configDirectory: URL, resume: String?, ink: Ink,
        elapsed: Double, client: WorkspaceClient, ports: [Int] = []
    ) {
        switch outcome {
        case .landed(let record, _):
            write(BoxEndRender.receipt(.init(
                agent: session.agent, record: record, place: place(session.project, home: session.home),
                tokens: session.resume?.tokens, memoryMiB: session.memoryMiB, resume: resume,
                exitStatus: session.exitStatus, spend: spend(session, record), ports: ports), ink: ink))
        case .stillRunning:
            let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: session.project)
            write(BoxEndRender.stillHere(
                agent: session.agent, seconds: elapsed,
                others: others(session.project, client: client, configDirectory: configDirectory, roster: roster),
                resume: resume, ink: ink))
            if let text = BoxEndRender.failure(outcome, project: session.project) { write(text) }
        case .busy where WorkspaceHosts.inspect(project: session.project) == .absent,
            .notTheBox where WorkspaceHosts.inspect(project: session.project) == .absent:
            write(landedElsewhere(session, configDirectory: configDirectory, resume: resume, ink: ink))
        default:
            if let text = BoxEndRender.failure(outcome, project: session.project) { write(text) }
        }
    }

    /// The landing another tab or the host did: its receipt.
    private static func landedElsewhere(_ session: Session, configDirectory: URL, resume: String?, ink: Ink) -> String {
        let log = BoxLandingLog(configDirectory: configDirectory)
        guard let record = log.records().last(where: {
            $0.project == session.project && $0.stuck == nil && $0.landedAt >= session.startedAt
        }) else {
            let who = session.agent.map { "rv " + DisplayedText.field($0) } ?? "box"
            return "\(ink.done) \(ink.name(who))" + ink.detail(" · box stopped") + "\n"
        }
        return BoxEndRender.receipt(.init(
            agent: session.agent, record: record, place: place(session.project, home: session.home),
            tokens: session.resume?.tokens, memoryMiB: session.memoryMiB, resume: resume,
            spend: spend(session, record)), ink: ink)
    }

    /// What this run cost, from the box's usage rows (`rv usage`).
    private static func spend(_ session: Session, _ record: BoxLandingRecord) -> String? {
        guard let home = session.home else { return nil }
        return BudgetRun.runSpend(
            samples: SpendMirror(home: home).samples(), project: session.project, agent: session.agent,
            from: session.startedAt.timeIntervalSince1970, to: record.landedAt.timeIntervalSince1970)
    }

    // MARK: rv box done

    /// `rv box done`: end this project's box now. `--all`: every box.
    static func endNow(all: Bool) throws {
        guard let configDirectory = configDirectory() else { try BoxRun.refuse(BoxPlan.noHome) }
        if all { return try endAll(configDirectory: configDirectory) }
        let project = try currentProject()
        let ink = Ink(palette)
        let home = BoxRun.passwdHome().flatMap { BoxRun.canonical($0.rawValue) }
        let endpoint: WorkspaceEndpoint
        switch WorkspaceHosts.inspect(project: project) {
        case .live(let live):
            endpoint = live
        case .absent:
            write(BoxDoneRender.noBox)
            return
        default:
            // Its helper is gone (a box run that never finished): starting
            // the project again recovers it.
            write(BoxEndRender.unfinished(place: place(project, home: home), ink: ink))
            throw ExitCode(1)
        }
        guard case .success(let client) = WorkspaceClient.connect(endpoint) else {
            try BoxRun.refuse(BoxStartFailure.refusal(WorkspaceCommandRun.hostNotReachableText))
        }
        let started = Date()
        var roster = BoxSharedBox.roster(configDirectory: configDirectory, project: project)
        // Read now: once the VM stops there is nothing left to read.
        let memory = BoxVMMemory.inUse(project: project)
        let ports = roster?.openPorts ?? []
        var stoppedOthers: [BoxEndRender.Other] = []
        if running(client, roster: roster, project: project) > 0 {
            let found = others(project, client: client, configDirectory: configDirectory, roster: roster)
            guard atTerminal else {
                write(BoxEndRender.endNowQuestion(found, ink: ink).components(separatedBy: "\n").dropLast().joined(separator: "\n")
                    + "\n  " + ink.detail("end it from your terminal: ") + ink.command("rv box done") + "\n")
                throw ExitCode(1)
            }
            _ = tcflush(STDIN_FILENO, TCIFLUSH)
            write(BoxEndRender.endNowQuestion(found, ink: ink))
            let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
            guard answer.isEmpty || answer == "y" || answer == "yes" else {
                write(BoxEndRender.kept(ink))
                return
            }
            var steps = InkSteps.stdout(palette: palette)
            steps.begin(BoxEndRender.stopping(found))
            let stopped = stopAgents(client, roster: roster, project: project, configDirectory: configDirectory)
            steps.finish { seconds in
                stopped ? .done(BoxEndRender.stoppedStep(found, agent: nil), detail: Ink.worthTiming(seconds)) : .none
            }
            guard stopped else {
                write(BoxEndRender.stillStarting(ink))
                throw ExitCode(1)
            }
            stoppedOthers = found
            roster = nil
        }
        let elsewhere = Session(project: project, agent: nil, startedAt: started, memoryMiB: memory, home: home, resume: nil)
        if WorkspaceHosts.inspect(project: project) == .absent {
            // Another tab ended it since rv connected.
            write(landedElsewhere(elsewhere, configDirectory: configDirectory, resume: nil, ink: ink))
            return
        }
        guard let source = BoxHomecomingSource.live(workspace: endpoint.workspace) else {
            write(BoxDoneRender.noSource)
            throw ExitCode(1)
        }
        let landed = land(
            source: source, workspace: endpoint.workspace, boxRoot: endpoint.canonicalPath, client: client, agent: nil,
            configDirectory: configDirectory, memoryMiB: memory, tokens: nil, askAtTerminal: atTerminal)
        switch landed.outcome {
        case .landed(var record, _):
            // The box began before this command: its time is the box's.
            record.startedAt = min(record.startedAt, started)
            var receipt = BoxEndRender.Receipt(
                agent: nil, record: record, place: place(project, home: home), tokens: nil, memoryMiB: memory,
                resume: nil, ports: ports)
            receipt.stoppedAgents = stoppedOthers.count
            write(BoxEndRender.receipt(receipt, ink: ink))
        case .stillRunning:
            write(BoxEndRender.stillStarting(ink))
            if let text = BoxEndRender.failure(landed.outcome, project: project) { write(text) }
            throw ExitCode(1)
        case let other:
            if WorkspaceHosts.inspect(project: project) == .absent {
                write(landedElsewhere(elsewhere, configDirectory: configDirectory, resume: nil, ink: ink))
                return
            }
            if let text = BoxEndRender.failure(other, project: project) { write(text) }
            throw ExitCode(1)
        }
    }

    /// `rv box done --all`: one question for every running agent, then each
    /// box ends in turn.
    private static func endAll(configDirectory: URL) throws {
        let ink = Ink(palette)
        guard let homeDirectory = BoxRun.passwdHome() else { try BoxRun.refuse(BoxPlan.noHome) }
        let home = BoxRun.canonical(homeDirectory.rawValue)
        let open = BoxRun.listings(home: homeDirectory).filter { $0.state == .open }
        guard open.isEmpty == false else {
            write("\(ink.done) No box is open.\n")
            return
        }
        var boxes: [(project: String, client: WorkspaceClient, endpoint: WorkspaceEndpoint, roster: BoxSeatRoster?)] = []
        var unreachable: [String] = []
        for listing in open {
            guard case .live(let endpoint) = WorkspaceHosts.inspect(project: listing.project),
                case .success(let client) = WorkspaceClient.connect(endpoint)
            else {
                // Gone since the list was read: it ended.
                if WorkspaceHosts.inspect(project: listing.project) != .absent { unreachable.append(listing.project) }
                continue
            }
            boxes.append((listing.project, client, endpoint,
                          BoxSharedBox.roster(configDirectory: configDirectory, project: listing.project)))
        }
        let busy = boxes.flatMap { box in
            running(box.client, roster: box.roster, project: box.project) > 0
                ? others(box.project, client: box.client, configDirectory: configDirectory, roster: box.roster) : []
        }
        if busy.isEmpty == false {
            guard atTerminal else {
                write(ink.detail("agents are still working; end them from your terminal: ") + ink.command("rv box done --all") + "\n")
                throw ExitCode(1)
            }
            _ = tcflush(STDIN_FILENO, TCIFLUSH)
            write(BoxEndRender.endNowQuestion(busy, ink: ink))
            let answer = (readLine() ?? "n").trimmingCharacters(in: .whitespaces).lowercased()
            guard answer.isEmpty || answer == "y" || answer == "yes" else {
                write(BoxEndRender.kept(ink))
                return
            }
        }
        var ended = 0
        var files = 0
        var memory = 0
        // Boxes still open at the end, and what else to say about them.
        var stillOpen = unreachable.count
        var failures = unreachable.map { BoxEndRender.unreachable(place: place($0, home: home), ink: ink) }
        var steps = InkSteps.stdout(palette: palette)
        for box in boxes {
            let where_ = place(box.project, home: home)
            steps.begin("Ending \(where_)")
            if running(box.client, roster: box.roster, project: box.project) > 0, stopAgents(box.client, roster: box.roster, project: box.project, configDirectory: configDirectory) == false {
                stillOpen += 1
                steps.finish { _ in .watched("\(where_) " + ink.detail("an agent did not stop · rv box done there")) }
                continue
            }
            if WorkspaceHosts.inspect(project: box.project) == .absent {
                steps.finish { _ in .done("\(where_)  " + ink.detail("already ended")) }
                continue
            }
            guard let source = BoxHomecomingSource.live(workspace: box.endpoint.workspace) else {
                stillOpen += 1
                steps.finish { _ in .stopped("\(where_) " + ink.detail("rv can't find what it started from")) }
                continue
            }
            let held = BoxVMMemory.inUse(project: box.project)
            let landed = land(
                source: source, workspace: box.endpoint.workspace, boxRoot: box.endpoint.canonicalPath, client: box.client, agent: nil,
                configDirectory: configDirectory, memoryMiB: nil, tokens: nil, askAtTerminal: false, animate: false)
            switch landed.outcome {
            case .landed(let record, _):
                ended += 1
                files += record.files
                memory += held ?? 0
                steps.finish { seconds in
                    .done("\(where_)  " + ink.detail("\(BoxDoneRender.count(record.files, "file")) landed"),
                          detail: Ink.worthTiming(seconds))
                }
            case _ where WorkspaceHosts.inspect(project: box.project) == .absent:
                steps.finish { _ in .done("\(where_)  " + ink.detail("already ended")) }
            case let other:
                stillOpen += 1
                steps.finish { _ in .stopped("\(where_) " + ink.detail("still open")) }
                if let text = BoxEndRender.failure(other, project: box.project) { failures.append(text) }
            }
        }
        write(BoxEndRender.allEnded(ended, files: files, memoryMiB: memory, stillOpen: stillOpen, ink: ink))
        if files > 0 { write("  " + ink.command("rv undo") + ink.detail(" in a project takes its landing back") + "\n") }
        failures.forEach(write)
        if stillOpen > 0 { throw ExitCode(1) }
    }

    // MARK: The landing

    /// Lands with live step rows at a terminal (Home, Receipt, Stopped),
    /// folded away once the receipt is ready. `folded` says the rows were
    /// shown and removed.
    static func land(
        source: BoxHomecomingSource, workspace: UUID, boxRoot: String, client: WorkspaceClient, agent: String?, configDirectory: URL,
        memoryMiB: Int?, tokens: Int?, askAtTerminal: Bool, animate: Bool = true
    ) -> (outcome: BoxLanding.Outcome, folded: Bool) {
        let ink = Ink(palette)
        let hold = BoxLandingHold(configDirectory: configDirectory, workspace: workspace)
        var rows = StepRows(steps: InkSteps.stdout(palette: palette), show: animate)
        let machine = BoxLandingMachine(
            source: source, boxRoot: boxRoot, trash: BoxTrash(configDirectory: configDirectory),
            log: BoxLandingLog(configDirectory: configDirectory), agent: agent, by: .you, now: Date.init,
            stillRunning: {
                running(client, roster: BoxSharedBox.roster(configDirectory: configDirectory, project: source.project),
                        project: source.project)
            },
            letIn: { holds in
                guard askAtTerminal else { return [] }
                var allowed: Set<String> = []
                for hold in holds {
                    _ = tcflush(STDIN_FILENO, TCIFLUSH)
                    write(BoxEndRender.heldQuestion(hold, ink: ink))
                    let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
                    if answer == "y" || answer == "yes" { allowed.insert(hold.relative) }
                }
                return allowed
            },
            step: { step in rows.step(step, tokens: tokens, memoryMiB: memoryMiB) },
            close: {
                switch client.closeWorkspace() {
                case .success:
                    return nil
                case .failure(.publishRejected(let image, let reason)):
                    return BoxLanding.CloseRefusal(
                        reason: reason.isEmpty ? "the host refused to publish the box" : DisplayedText.field(reason),
                        retainedImage: image.isEmpty ? nil : image)
                case .failure(let error):
                    return BoxLanding.CloseRefusal(reason: WorkspaceCommandRun.text(error), retainedImage: nil)
                }
            })
        let outcome = BoxLanding.run(machine)
        let landed = if case .landed = outcome { true } else { false }
        if landed { hold.release() }
        return (outcome, rows.end(landed: landed, memoryMiB: memoryMiB))
    }

    /// The live rows of one landing; the machine's step closure drives them.
    private struct StepRows {
        var steps: InkSteps
        let show: Bool
        var shown = 0
        var files = 0
        var numbers = ""

        init(steps: InkSteps, show: Bool) {
            self.steps = steps
            self.show = show && steps.animate
        }

        mutating func step(_ step: BoxLanding.Step, tokens: Int?, memoryMiB: Int?) {
            guard show else { return }
            switch step {
            case .bringingHome(let files, let added, let removed):
                self.files = files
                numbers = added == 0 && removed == 0 ? "" : "+\(BoxDoneRender.grouped(added)) −\(BoxDoneRender.grouped(removed))"
                if files > 0 { steps.begin(BoxEndRender.bringing(files)) }
            case .closing:
                if files > 0 {
                    let files = self.files, numbers = self.numbers
                    steps.finish { .done(BoxEndRender.homeStep(files: files, lines: numbers), detail: Ink.worthTiming($0)) }
                    steps.begin(BoxEndRender.reading)
                    steps.finish { .done(BoxEndRender.receiptStep(tokens: tokens), detail: Ink.worthTiming($0)) }
                    shown = 2
                }
                steps.begin(BoxEndRender.stoppingBox)
            }
        }

        /// Ends the open row; on a landing, the rows fold away for the receipt.
        mutating func end(landed: Bool, memoryMiB: Int?) -> Bool {
            guard show else { return false }
            if steps.stepOpen {
                if landed {
                    steps.finish { .done(BoxEndRender.stoppedBoxStep(memoryMiB: memoryMiB), detail: Ink.worthTiming($0)) }
                    shown += 1
                } else {
                    steps.abandon()
                }
            }
            guard landed, shown > 0 else { return false }
            Thread.sleep(forTimeInterval: 0.35)
            FileHandle.standardOutput.write(Data("\u{1B}[\(shown)A\u{1B}[J".utf8))
            return true
        }
    }

    // MARK: Who's in the box

    /// Agents still running: the host's running runtimes, and agents
    /// stepped away from the VM (they have no runtime on the host).
    /// A host rv can't ask counts as one running: nothing ends over it.
    /// A host that closed since (another tab landed the box) runs nothing.
    static func running(_ client: WorkspaceClient, roster: BoxSeatRoster?, project: String) -> Int {
        let detached = roster?.seats.filter(\.detached).count ?? 0
        switch client.listRuntimes() {
        case .success(let runtimes): return runtimes.filter(\.running).count + detached
        case .failure:
            if WorkspaceHosts.inspect(project: project) == .absent { return detached }
            return 1 + detached
        }
    }

    /// Who they are, as the run notes and the VM's roster name them.
    static func others(
        _ project: String, client: WorkspaceClient, configDirectory: URL, roster: BoxSeatRoster?
    ) -> [BoxEndRender.Other] {
        let now = Date()
        let notes = BoxRunNotes(configDirectory: configDirectory).live(in: project).filter { $0.pid != getpid() }
        var found = notes.map {
            BoxEndRender.Other(agent: $0.agent, place: $0.tty, seconds: now.timeIntervalSince($0.startedAt))
        }
        for seat in roster?.seats ?? [] where seat.detached {
            found.append(.init(agent: seat.agent, place: "stepped away (Ctrl-] d)", seconds: nil))
        }
        let attached: Int
        switch client.listRuntimes() {
        case .success(let runtimes): attached = runtimes.filter(\.running).count
        case .failure: attached = WorkspaceHosts.inspect(project: project) == .absent ? 0 : 1
        }
        let unnamed = attached - notes.count
        if unnamed > 0 { found += Array(repeating: .init(agent: "an agent", place: nil, seconds: nil), count: unnamed) }
        return found
    }

    /// Asks every agent in the box to stop as a closed window would. The
    /// micro-VM's helper ends each one (their work exported first); a cage
    /// runtime is cancelled. True once none runs, within ``stopWait``.
    static func stopAgents(
        _ client: WorkspaceClient, roster: BoxSeatRoster?, project: String, configDirectory: URL
    ) -> Bool {
        if let roster {
            _ = kill(roster.holderPID, SIGTERM)
        } else if case .success(let runtimes) = client.listRuntimes() {
            for runtime in runtimes where runtime.running { _ = client.cancelRuntime(runtime.runtime) }
        }
        let deadline = Date().addingTimeInterval(stopWait)
        while Date() < deadline {
            let now = BoxSharedBox.roster(configDirectory: configDirectory, project: project)
            if running(client, roster: now, project: project) == 0 { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }

    static let stopWait: TimeInterval = 25

    // MARK: Leftovers

    /// At each start (choice 8): box helpers from an older rv that nothing
    /// is attached to are stopped. The `Tidied` row's words, or nil.
    /// Micro-VMs left on that their own seat list proves empty, and no
    /// helper claims, are turned off too (never this project's: its start
    /// may join it).
    static func tidyAtStart(home: String?, project: String) -> String? {
        var ended = 0
        if case .checked(let helpers, _) = BoxHelperFix.view(BoxHelperFix.scan(), home: home, now: Date()) {
            let stoppable = helpers.filter(\.facts.isBatchStoppable)
            if stoppable.isEmpty == false { ended = BoxHelperProbe.stopper().stop(stoppable.map(\.facts)).stopped.count }
        }
        let mine = BoxRun.canonical(project) ?? project
        var vms = 0
        for hold in BoxHelperProbe.vmHolds() ?? [] where hold.empty == true {
            guard let workspace = hold.workspace, workspace != project, (BoxRun.canonical(workspace) ?? workspace) != mine
            else { continue }
            if BoxHelperProbe.stopHold(pid: hold.pid, workspace: workspace) { vms += 1 }
        }
        return BoxEndRender.tidied(ended, vms: vms)
    }

    // MARK: Bare rv

    /// Bare `rv`'s box block: the boxes on now, and what rv ended on its
    /// own since you last looked (then marked seen).
    static func bareBlock(home: HomeDirectory, palette: Palette) -> [String] {
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let shownHome = BoxRun.canonical(home.rawValue)
        let running = BoxRun.listings(home: home).filter { $0.state == .open }.map {
            BoxEndRender.Running(project: $0.project, agents: $0.running,
                                 memoryMiB: $0.memoryInUseMiB)
        }
        let log = BoxLandingLog(configDirectory: configDirectory)
        // A stuck box that is no longer open needs nothing.
        let away = log.unseen(now: Date()).filter { record in
            record.stuck == nil || running.contains { $0.project == record.project }
        }
        let lines = BoxEndRender.bareBlock(running: running, away: away, home: shownHome, ink: Ink(palette))
        if away.isEmpty == false { log.markSeen(away.filter { $0.stuck == nil }) }
        return lines
    }

    // MARK: Plumbing

    private static func currentProject() throws -> String {
        guard let surroundings = BoxRun.live() else { try BoxRun.refuse(BoxPlan.missingFolder) }
        switch BoxPlan.projectRoot(
            from: surroundings.workingDirectory, home: surroundings.home, homeAliases: surroundings.homeAliases,
            hasGitEntry: surroundings.hasGitEntry, identity: surroundings.identity)
        {
        case .failure(let refusal): try BoxRun.refuse(refusal)
        case .success(let root): return root
        }
    }

    static func configDirectory() -> URL? {
        BoxRun.passwdHome().map { RVPolicyPaths.configDirectory(home: $0) }
    }

    static var atTerminal: Bool { isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1 }
    #else
    static func endNow(all: Bool) throws { try BoxRun.refuse(BoxPlan.linuxHostRefusal) }
    #endif

    /// The project as the person types it (`~/rv_test`).
    static func place(_ project: String, home: String?) -> String {
        DisplayedText.field(BoxPlan.shellPath(project, home: home))
    }

    static let palette = BoxInk.palette(
        isTerminal: isatty(STDOUT_FILENO) == 1, environment: CLIProcess.environment())

    static func write(_ text: String) {
        guard text.isEmpty == false else { return }
        FileHandle.standardOutput.write(Data(text.utf8))
    }
}
