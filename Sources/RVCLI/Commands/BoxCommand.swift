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

/// `rv box <agent>`: one front door over `rv workspace run`. It finds the
/// project, the agent and the resource profile, then launches exactly as
/// `rv workspace run` would; the workspace host enforces every wall.
///
/// `list` and `setup mac` are read from the captured words: a passthrough
/// capture takes every word after the flags, a subcommand name included.
struct BoxCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "box",
        abstract: "Run an agent in a box for this project."
    )

    static let usage = [
        HelpRow(
            name: "rv box [--linux | --mac] [--profile <id>] [<agent> [args...]]",
            description: "Run an agent in a box for this repo, found on your PATH; with no agent, open the box shell"),
        HelpRow(
            name: "rv box [--linux | --mac] [--profile <id>] -- <command> [args...]",
            description: "Run any command in the box"),
        HelpRow(name: "rv box list [--json]", description: "Every box: what its agent does now, for how long, its memory, and what needs you. At your terminal it stays open: ↑↓ move, enter opens one, space ticks, x closes, esc leaves. --json writes schema rv.boxes.v1"),
        HelpRow(name: "rv box close [<folder> | --all]", description: "End boxes now: their work lands (rv undo in the folder takes it back) and they stop. Also puts back a folder hidden behind a dead box, frees one whose box lost its disk, and clears what rv's own tests left. With no folder, pick at your terminal; the ones that didn't end are ticked"),
        HelpRow(name: "rv box sent [--all] [--json]", description: "What the agent sent out, from rv's audit trail: uploads to new sites with bytes, API calls by service with refusals, pushes by repo and branch, and what rv blocked. Last session by default; --all for 30 days; --json writes schema rv.box.sent.v1. Never a secret value"),
        HelpRow(name: "rv box setup mac", description: "Build the Mac box image now, in the foreground (about 26 GB)"),
        HelpRow(name: "rv box tidy [--yes]", description: "Move old box images to a 7-day trash; boxes with unsaved work are never touched. --yes answers the one question, so a script or an agent may run it"),
        HelpRow(name: "rv box done [--all]", description: "End this folder's box now: its work lands and it stops. A box ends by itself when its last agent exits; --all ends every box"),
        HelpRow(name: "rv box default [on | off]", description: "Boxed by default: rv opencode starts in a box and every boxed session ends with rv box done. Off until you turn it on; on or off needs you at your terminal and Touch ID or your password"),
    ]

    static let flags = [
        HelpRow(name: "--linux", description: "A network-less Linux micro-VM booted from \(BoxWall.linuxImage), fetched once (macOS 26+, Apple silicon); a bare name runs from the VM's PATH"),
        HelpRow(name: "--mac", description: "A network-less macOS VM cloned from the Mac box image (macOS 27); build it once with rv box setup mac"),
        HelpRow(name: "--verbose", description: "When a box can't start, also print the workspace host's own words"),
        HelpRow(name: "--profile", description: "Resource profile to stage. Default: the one profile that serves this agent here, else the defaultProfile in runtime-resources.json, else none. A VM box never stages a profile that shares host files"),
    ]

    /// Words offered after `rv box`: the known agents, `list` and `setup`.
    static let completions = RuntimeAgentEntries.known + ["list", "close", "sent", "setup", "tidy", "done", "default"]

    @Flag(name: .long, help: "Run in a network-less Linux micro-VM.")
    var linux = false

    @Flag(name: .long, help: "Run in a network-less macOS VM.")
    var mac = false

    @Option(name: .long, help: "Owner resource profile ID to stage. Default: the profile that serves this agent here.")
    var profile: String?

    @Flag(name: .long, help: "When a box can't start, also print the workspace host's own words.")
    var verbose = false

    @Argument(
        parsing: .captureForPassthrough,
        help: "An agent name and its arguments, -- and a command, list, close, sent, tidy, done, default, or setup mac.",
        completion: .list(BoxCommand.completions))
    var words: [String] = []

    func run() async throws {
        let target: BoxTarget
        switch BoxPlan.target(words) {
        case .failure(let refusal): try BoxRun.refuse(refusal)
        case .success(let value): target = value
        }
        if let refusal = BoxPlan.checkFlags(linux: linux, mac: mac, profile: profile, target: target) {
            try BoxRun.refuse(refusal)
        }
        switch target {
        case .list(let rest):
            if rest.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            let list = try BoxListCommand.parse(rest)
            try await list.run()
        case .sent(let rest):
            if rest.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            try BoxSentCommand.parse(rest).run()
        case .setupMac:
            try BoxRun.setupMac()
        case .tidy(let yes):
            if words.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            try BoxTidyRun.run(yes: yes)
        case .done:
            if words.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            try BoxEnd.endNow(all: words.contains("--all"))
        case .close(let request):
            if words.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            try await BoxCloseRun.run(request)
        case .defaultSwitch(let request):
            if words.contains(where: { $0 == "--help" || $0 == "-h" }) {
                _ = HelpDispatch.tryEmit(arguments: ["box", "--help"])
                return
            }
            try await BoxDefaultFlow.run(request)
        case .agent(let name, let arguments) where BoxAgentLogin(agentName: name) != nil:
            // `rv box claude` is `rv claude` spelled long: the same wall choice.
            try await BoxAgentFrontDoor.run(
                agent: name, arguments: arguments, linux: linux, mac: mac, profile: profile, verbose: verbose)
        case .shell, .agent, .command:
            try await BoxRun.run(linux: linux, mac: mac, profile: profile, captured: words, verbose: verbose)
        }
    }
}

/// `rv box list`. Not a registered subcommand: `BoxCommand` hands it the
/// words after `list`.
struct BoxListCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "Every box, and what needs you."
    )

    @OptionGroup
    var format: FormatFlags

    func run() async throws {
        let ctx = CommandContext.current(command: "box list", format: format)
        #if os(macOS)
        let home = try ctx.requireHome()
        if ctx.explicitRobot {
            let document = BoxListRender.document(BoxRun.listings(home: home), stranded: BoxRun.strandedMounts())
            ctx.writeStdout(try RobotJSON.encode(document, options: .compactISO8601) + "\n")
            return
        }
        let shownHome = BoxRun.canonical(home.rawValue)
        let ink = Ink(ctx.appearance.palette)
        let environment = CLIProcess.environment()
        // A person at a terminal gets the list as drawn; an agent, a pipe
        // or CI plain words and whole paths, never what an agent did.
        guard isatty(STDOUT_FILENO) == 1, AgentHostMarkers.underAnAgent(in: environment) == false else {
            let now = Date()
            let rows = BoxRows.rows(BoxRun.listings(home: home), stranded: BoxRun.strandedNow(), now: now)
            ctx.writeStdout(BoxListView(rows: rows, home: shownHome, now: now).plain())
            return
        }
        let seams = BoxBoardRun.Seams.live(
            home: home, shownHome: shownHome, configDirectory: RVPolicyPaths.configDirectory(home: home))
        if InkPicker.available(environment: environment) {
            let rows = seams.read(false)
            if await BoxBoardRun.run(rows, seams: seams, home: shownHome, ink: ink) { return }
        }
        ctx.writeStdout(BoxListView(
            rows: seams.read(true), home: shownHome, columns: InkLiveLine.window().columns, ink: ink).text())
        #else
        let note = "boxes run on macOS only today"
        if ctx.explicitRobot {
            ctx.writeStdout(try RobotJSON.encode(BoxListRender.document([]), options: .compactISO8601) + "\n")
        } else {
            ctx.writeStdout(BoxListView(rows: [], ink: Ink(ctx.appearance.palette)).text(platformNote: note))
        }
        #endif
    }
}

/// The imperative shell of `rv box`: reads the machine, then hands the
/// launch `BoxPlan` resolved to `WorkspaceCommandRun`.
enum BoxRun {
    static func run(
        linux: Bool, mac: Bool, profile: String?, captured: [String], verbose: Bool = false,
        presentation: BoxPresentation = .asked, offerSignIn: Bool = true, line: InkLiveLine? = nil,
        steps: BoxStartSteps? = nil
    ) async throws {
        #if !os(macOS)
        try refuse(BoxPlan.linuxHostRefusal)
        #else
        let clock = ContinuousClock()
        let started = clock.now
        // The front door's spinner steps aside before any refusal here.
        guard let surroundings = live() else { line?.stop(); try refuse(BoxPlan.missingFolder) }
        let start: BoxStart
        switch BoxPlan.start(
            linux: linux, mac: mac, profile: profile, captured: captured, surroundings: surroundings)
        {
        case .failure(let refusal): line?.stop(); try refuse(refusal)
        case .success(let value): start = value
        }
        switch start {
        case .shell(let project):
            line?.stop()
            guard isatty(STDIN_FILENO) == 1, isatty(STDOUT_FILENO) == 1 else {
                try refuse(BoxPlan.shellNeedsTerminal)
            }
            try await WorkspaceTUICommand.run(project)
        case .launch(let launch):
            // The spinner runs from here until the agent draws (`rv claude`
            // started it earlier), so no wait is ever silent.
            let line = line ?? InkLiveLine.start(
                BoxStartSteps.startingBox, palette: stderrPalette, isTerminal: isatty(STDERR_FILENO) == 1)
            defer { line.stop() }
            // A box whose volume went with a logout is sorted out before any
            // download, never after it.
            try await BoxRecoveryOffer.settle(project: launch.project, line: line)
            let ink = Ink(stderrPalette)
            let shown = DisplayedText.field(BoxPlan.displayPath(launch.project, home: surroundings.home))
            let steps = steps ?? BoxStartSteps(
                line: line, ink: ink, header: BoxStartSteps.header(agent: launch.agentName ?? "box", shownPath: shown, ink: ink))
            try runLaunch(
                launch, surroundings: surroundings, verbose: verbose, presentation: presentation,
                offerSignIn: offerSignIn, line: line, steps: steps
            ) {
                let elapsed = started.duration(to: clock.now).components
                return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            }
        }
        #endif
    }

    static func seconds(since start: ContinuousClock.Instant) -> Double {
        let elapsed = start.duration(to: ContinuousClock.now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    /// `rv box setup mac`: the Mac image's one-time build, in the foreground.
    static func setupMac() throws {
        #if !os(macOS)
        try refuse(BoxPlan.linuxHostRefusal)
        #else
        guard let options = BoxWall.mac.microVM else { return }
        let directory = canonical(FileManager.default.currentDirectoryPath) ?? "/"
        let prepared: WorkspaceMicroVM.Prepared
        do throws(WorkspaceMicroVM.Unready) {
            prepared = try WorkspaceMicroVM.prepare(
                options, project: directory, willBuild: { writeStderr(BoxPlan.setupStartLine) })
        } catch {
            try refuse(BoxPlan.refusal(error))
        }
        writeStderr(BoxPlan.setupFinishedText(prepared))
        #endif
    }

    #if os(macOS)
    /// One add-on (Swift) before the box starts: nothing shows when it is
    /// already on this Mac; otherwise a row downloads it once. True when
    /// the box will have it. A stopped download is not a refusal: the box
    /// starts without it and says so (an amber `!`), unless Ctrl-C.
    private static func addAddon(
        _ addon: BoxAgentImage.Addon, project: String, steps: BoxStartSteps, boxWord: String, line: InkLiveLine,
        interrupted: () -> Bool, again: String
    ) throws -> Bool {
        guard let options = MicroVMLaunchOptions(image: addon.reference) else { return false }
        let label = BoxAddons.rowLabel(addon)
        let began = ContinuousClock.now
        let tracked = Locked(BoxImageProgress())
        let shown = Locked(false)
        do throws(WorkspaceMicroVM.Unready) {
            try WorkspaceMicroVM.ensureReady(options, project: project, stamped: false) { event in
                if case .ready = event { return }
                let progress = tracked.withLock { progress in
                    progress.take(event, at: seconds(since: began))
                    return progress
                }
                shown.set(true)
                steps.showHeader()
                steps.expand()
                steps.update("Box", BoxAddonWords.boxWaiting(addon))
                steps.update(label, BoxAddonWords.row(addon, progress))
            }
        } catch {
            if interrupted() {
                line.stop()
                try refuse(BoxImageAgain.interrupted(tracked.value, again: again))
            }
            steps.showHeader()
            steps.expand()
            steps.done(label, BoxAddonWords.failed, seconds: nil, warned: true, note: BoxAddonWords.again)
            steps.update("Box", InkLiveRow("starting the \(boxWord)"))
            return false
        }
        if shown.value {
            let bytes = max(tracked.value.imageBytes, tracked.value.total)
            steps.done(label, BoxAddonWords.done(addon, bytes: bytes), seconds: seconds(since: began))
            steps.update("Box", InkLiveRow("starting the \(boxWord)"))
        }
        return true
    }

    private static func runLaunch(
        _ launch: BoxLaunch, surroundings: BoxSurroundings, verbose: Bool, presentation: BoxPresentation,
        offerSignIn: Bool = true, mayRetry: Bool = true, line: InkLiveLine, steps: BoxStartSteps,
        elapsed: () -> Double
    ) throws {
        let vm = BoxAgentFrontDoor.vmLaunch(
            wall: launch.wall, executable: launch.executable, arguments: launch.arguments)
        let microVM = vm.options
        // Ctrl-C while the box starts stops the start cleanly: a download
        // keeps what arrived, a box this start opened is closed again.
        let stopping = Locked(false)
        let interrupt = BoxStartInterrupt.begin {
            stopping.set(true)
            line.set(BoxImageAgain.stopping)
        }
        defer { interrupt.end() }
        let opensNewBox = WorkspaceHosts.inspect(project: launch.project) == .absent
        let launchBegan = Date()
        let again = BoxImageAgain.command(agent: launch.agentName, presentation: presentation)
        if case .frontDoor = presentation { steps.showHeader() }
        #if os(macOS)
        // Leftovers from an older rv go first, with one row (choice 8).
        if let tidied = BoxEnd.tidyAtStart(home: surroundings.home, project: launch.project) {
            steps.expand()
            steps.done("Tidied", tidied, seconds: nil)
        }
        #endif
        let boxWord = BoxStartLine.wallWord(launch.wall)
        // The Box row spins from here: a quick image check is part of the
        // start; a download or unpack gets its own row first.
        var boxBegan = ContinuousClock.now
        steps.begin("Box", InkLiveRow("starting the \(boxWord)"))
        if let microVM {
            let began = ContinuousClock.now
            let tracked = Locked(BoxImageProgress())
            do throws(WorkspaceMicroVM.Unready) {
                try WorkspaceMicroVM.ensureReady(microVM, project: launch.project) { event in
                    if case .ready = event { return }
                    let now = seconds(since: began)
                    let progress = tracked.withLock { progress in
                        progress.take(event, at: now)
                        return progress
                    }
                    steps.showHeader()
                    // Anything to download or unpack makes this a slow start.
                    steps.expand()
                    steps.drop("Box")
                    steps.update("Image", progress.row)
                    steps.footer(progress.unpacking ? nil : BoxImageWords.fact(agent: launch.agentName ?? "box", seconds: now))
                }
            } catch {
                line.stop()
                if interrupt.happened { try refuse(BoxImageAgain.interrupted(tracked.value, again: again)) }
                if case .downloadStopped(_, let why, let detail) = error {
                    try refuse(tracked.value.refusal(why, again: again), detail: verbose ? BoxStartFailure.detail(detail) : nil)
                }
                try refuse(BoxPlan.refusal(error))
            }
            steps.footer(nil)
            if let detail = tracked.value.doneDetail {
                steps.done("Image", detail, seconds: seconds(since: began), short: tracked.value.doneShort)
                boxBegan = ContinuousClock.now
                steps.begin("Box", InkLiveRow("starting the \(boxWord)"))
            } else {
                steps.drop("Image")
                if steps.isRunning("Box") == false { steps.begin("Box", InkLiveRow("starting the \(boxWord)")) }
            }
        }
        // Swift for a folder with a Package.swift: its own row the first
        // time only; a failed download starts the box without it.
        let wantedAddons = microVM == nil ? [] : BoxAddons.wanted(project: launch.project)
        var attachedAddons: [BoxAgentImage.Addon] = []
        for addon in wantedAddons {
            if try addAddon(addon, project: launch.project, steps: steps, boxWord: boxWord, line: line,
                            interrupted: { interrupt.happened }, again: again) {
                attachedAddons.append(addon)
            }
        }
        let boxMemoryMiB = BoxAddons.memoryMiB(base: microVM?.memoryMiB, addons: wantedAddons)
        if interrupt.happened {
            line.stop()
            try refuse(BoxImageAgain.interrupted(nil, again: again))
        }
        let home = surroundings.home
        let workingDirectory = surroundings.workingDirectory
        // A shared box: a second agent without git is asked first.
        let seatHome = launch.wall == .linux ? passwdHome() : nil
        let seatConfig = seatHome.map { RVPolicyPaths.configDirectory(home: $0) }
        if let seatConfig {
            do {
                try BoxSeatFlow.beforeLaunch(
                    project: launch.project, hasGit: surroundings.hasGitEntry(launch.project),
                    configDirectory: seatConfig, beforeAsking: line.pause)
            } catch let refusal as BoxRefusal {
                try refuse(refusal)
            }
        }
        // Agents already in this box: the Ready row names them (choice 11).
        let alreadyIn = seatConfig.map { BoxSeatFlow.alreadyIn(project: launch.project, configDirectory: $0) } ?? []
        let joinedBranch = Locked<String?>(nil)
        // `rv claude` offered it already, before wiring the profile.
        if offerSignIn, let rvHome = CLIProcess.home() {
            line.pause()
            LoginFirstRun.run(
                agentName: launch.agentName, executable: launch.executable, profileID: launch.profile?.id,
                home: rvHome, say: writeStderr)
        }
        if presentation == .asked { line.say(BoxInk.paint(BoxPlan.headerLine(launch, home: home), palette: stderrPalette)) }
        // Claude's own resume lines would start it unboxed on the Mac: they
        // stay off the terminal, and rv's line names their session, boxed.
        var resumeHint: ClaudeResumeHint? =
            BoxPlan.offersResume(agentName: launch.agentName, wall: launch.wall) ? ClaudeResumeHint() : nil
        // 7.4: read before the launch, so the box's own servers are not listed.
        let cagePorts = launch.wall == .cage && presentation == .asked ? CageLocalPorts.discover() : nil
        // Boxed by default: the review comes on the way home, at a
        // terminal. Anywhere else the exit line says how to ask for it.
        let launchedAt = Date()
        #if os(macOS)
        // What the VM really holds, read while it runs: the receipt says
        // what stopping it gave back, and a stopped VM can't be read.
        let memorySampler = launch.wall == .linux ? BoxVMMemory.Sampler(project: launch.project) : nil
        #endif
        let comeHome = { (resumeHint: ClaudeResumeHint?, exitStatus: Int32) in
            // The agent can leave the cursor mid-line; rv's lines start at
            // the left edge, on a line of their own (B26).
            if isatty(STDERR_FILENO) == 1, let window = LocalTerminalWindow.current(fd: STDERR_FILENO) {
                FileHandle.standardError.write(Data(BoxFreshLine.text(columns: window.columns).utf8))
            }
            // Joining agents' work: their branches, into your repository.
            if let seatHome, let seatConfig {
                for line in BoxSeatFlow.afterRun(project: launch.project, home: seatHome, configDirectory: seatConfig) {
                    writeStderr(line + "\n")
                }
            }
            let atTerminal = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
            // OpenCode's run receipt first, then the box's end, then its hints.
            let receipt = launch.agentName.flatMap(BoxAgentLogin.init(agentName:)) == .opencode && atTerminal
                ? OpenCodeReceiptScreen(ink: Ink(BoxInk.palette(isTerminal: true, environment: CLIProcess.environment())))
                : nil
            if let receipt {
                let found = launch.wall == .linux
                    ? OpenCodeReceiptFetch.fetch(project: launch.project, launchedAt: launchedAt) : nil
                let lines = receipt.lines(found, seconds: Date().timeIntervalSince(launchedAt))
                print(lines.joined(separator: "\n"))
            }
            defer { if let receipt { print(receipt.hints().joined(separator: "\n")) } }
            // The box ends when its last agent does: the work lands, the box
            // stops, a short receipt (approved 19 Dec 2026).
            #if os(macOS)
            BoxEnd.afterAgent(BoxEnd.Session(
                project: launch.project, agent: launch.agentName, startedAt: launchedAt,
                memoryMiB: memorySampler?.finish(), home: home,
                resume: resumeHint, exitStatus: exitStatus))
            #endif
        }
        let boxStarted = boxBegan
        line.resume()
        defer { line.stop() }
        // Said once the agent draws its first output, so Ready never shows
        // while the box is still booting or copying the project in.
        var launchedSeconds: Double?
        let copyBegan = Locked<ContinuousClock.Instant?>(nil)
        // Once the agent draws, the start is over: no late step lands.
        let finished = Locked(false)
        // The front door's steps fold into one Ready line at the agent's
        // first output, before its first byte reaches the screen.
        // `wait` is the session's hold: the agent's first screen waits
        // behind Ready while its output is still read.
        func frontDoorReady(wait: (Double) -> Void) {
            // `box_start`: the agent drew, the start worked (a plain
            // `rv box` start has not begun one, so says nothing).
            BoxStartAnalytics.ready(wall: launch.wall, seconds: launchedSeconds ?? elapsed())
            guard case .frontDoor(let firstStart, var summary) = presentation else { return }
            summary?.sharing = BoxStartLine.sharing(others: alreadyIn, branch: joinedBranch.value)
            summary?.addons = attachedAddons.map(BoxAddons.readyWord)
            let leftOut = summary?.leftOut ?? []
            defer { leftOut.forEach { $0.remember() } }
            var next: String?
            if case .none(let command) = launch.keys { next = command }
            guard let summary, verbose == false else {
                next = next ?? CLIProcess.home().flatMap { rvHome in
                    BoxClaudeLoginHost.hint(
                        agent: launch.agentName.flatMap(BoxAgentLogin.init(agentName:))
                            ?? BoxAgentLaunchStaging.agent(executable: launch.executable, arguments: launch.arguments),
                        wall: launch.wall, configDirectory: RVPolicyPaths.configDirectory(home: rvHome))
                }
                line.stop()
                writeTerminal(BoxFrontDoorLines.readyLines(
                    wall: launch.wall, seconds: launchedSeconds ?? elapsed(), firstStart: firstStart, next: next,
                    palette: stderrPalette)
                    + BoxLeftOut.lines(leftOut, columns: InkLiveLine.window().columns, ink: Ink(stderrPalette))
                    .map { $0 + "\n" }.joined(), painted: true)
                return
            }
            // Ready comes from the agent's first output; the holds that
            // let it be read are not part of the start's time.
            let total = Self.seconds(since: summary.started)
            steps.done("Box", BoxStartLine.boxDetail(wall: launch.wall, cpus: microVM?.cpus, memoryMiB: boxMemoryMiB),
                       seconds: Self.seconds(since: boxStarted), short: boxWord, wait: wait)
            if let began = copyBegan.value {
                steps.done("Folder", DisplayedText.field(PathText.lastComponent(launch.project)),
                           seconds: Self.seconds(since: began), wait: wait)
            }
            let keys = summary.logins + summary.projectKeys + (summary.maskedKeys?.value(waitingMilliseconds: 150) ?? 0)
            steps.fold(BoxStartLine.ready(
                summary, wall: launch.wall, keys: keys, seconds: total,
                folder: steps.isExpanded, next: next, columns: InkLiveLine.window().columns, ink: Ink(stderrPalette)),
                wait: wait)
        }
        // A start still going after three seconds shows its steps; after a
        // few more it is usually waiting on a macOS window: the Box row
        // says so.
        let launchDone = Locked(false)
        DispatchQueue.global().asyncAfter(deadline: .now() + BoxStartSteps.expandAfter) {
            if finished.value == false, stopping.value == false { steps.expand() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + BoxImageAgain.slowLaunchAfter) {
            guard launchDone.value == false, stopping.value == false, finished.value == false else { return }
            steps.update("Box", BoxImageAgain.slowLaunchRow(boxWord))
        }
        defer { launchDone.set(true) }
        // Who works in which box, for the lines that name the agents still there.
        let runNotes = passwdHome().map { BoxRunNotes(configDirectory: RVPolicyPaths.configDirectory(home: $0)) }
        runNotes?.write(BoxRunNote(
            project: launch.project, agent: launch.agentName ?? PathText.lastComponent(launch.executable),
            pid: getpid(),
            tty: ttyname(STDIN_FILENO).map { PathText.lastComponent(String(cString: $0)) }, startedAt: launchedAt))
        defer { runNotes?.remove(pid: getpid()) }
        do {
            // The ✓ lines wait for the host's launch, so a refused launch
            // never shows them above its ✕.
            try WorkspaceCommandRun.runInteractive(
                project: launch.project,
                executable: vm.executable,
                arguments: vm.arguments,
                hook: launch.hook,
                rows: nil,
                columns: nil,
                resourceProfileID: launch.profile?.id,
                microVM: microVM,
                resumeHint: &resumeHint,
                agentGetsInterrupts: true,
                interrupted: { interrupt.happened },
                closesOnInterrupt: opensNewBox,
                onFirstOutput: { wait in
                    finished.set(true)
                    if case .frontDoor = presentation { frontDoorReady(wait: wait) }
                    line.stop()
                    // The agent has the terminal (raw mode keeps Ctrl-C for
                    // it); Ctrl-C is rv's own again.
                    interrupt.end()
                },
                // The helper's own lines before the agent draws: the copy
                // in on a first start is its own step beside the Box row,
                // anything else is one ◐ line above them (raw mode: "\r\n").
                onStartNote: { note in
                    if let branch = BoxSeatLines.joinedBranch(note) {
                        joinedBranch.set(branch)
                        return
                    }
                    switch BoxStartNoteWords.said(DisplayedText.field(note)) {
                    case .spinner:
                        steps.expand()
                        copyBegan.set(ContinuousClock.now)
                        let name = DisplayedText.field(PathText.lastComponent(launch.project))
                        steps.begin("Folder", InkLiveRow("copying \(name) into its box", right: "only the first time"))
                    case .line(let text):
                        line.say(BoxInk.paint(
                            "  \(CommandVocabulary.Glyph.watched.rawValue) \(text)\r\n", palette: stderrPalette))
                        line.resume()
                    }
                },
                readyAtAgentStart: BoxPrintRun.isPrint(executable: vm.executable, arguments: vm.arguments),
                onLaunched: {
                    launchDone.set(true)
                    launchedSeconds = elapsed()
                    switch presentation {
                    case .asked:
                        line.say(BoxInk.paint(BoxPlan.launchedLines(
                            launch, seconds: elapsed(), home: home, workingDirectory: workingDirectory,
                            wallLines: launch.wall == .cage ? BoxPlan.cageLines(ports: cagePorts) : []),
                            palette: stderrPalette))
                    case .byDefault:
                        line.say(BoxInk.paint(BoxPlan.boxedLine(launch, home: home), palette: stderrPalette))
                    case .frontDoor:
                        break
                    }
                }
            )
        } catch let exit as ExitCode {
            line.stop()
            if interrupt.happened {
                writeStderr(BoxImageAgain.stoppedText(project: launch.project, home: home, closed: opensNewBox))
                throw exit
            }
            // The runtime ran and exited; its writes are still in the box.
            // The review says why when it can't run; the runtime's own
            // exit status is what this command exits with.
            comeHome(resumeHint, exit.rawValue)
            throw exit
        } catch let error as ValidationError {
            line.stop()
            // A refused trust pin can look like an unreachable host: ask
            // the installed helper's peer-trust check only then. A helper
            // from an older rv still running reads the same way; look for
            // one first, and offer to stop it at a terminal.
            let mayBeTrust = BoxStartFailure.mayBeTrust(error.message)
            let stale = mayBeTrust
                ? BoxHelperFix.view(BoxHelperFix.scan(), home: home, now: Date()).stale : []
            if stale.isEmpty == false, mayRetry,
               try BoxHelperFix.offerStop(stale, agent: launch.hook?.displayName, palette: stderrPalette) {
                try runLaunch(
                    launch, surroundings: surroundings, verbose: verbose, presentation: presentation,
                    offerSignIn: false, mayRetry: false, line: line, steps: steps, elapsed: elapsed)
                return
            }
            let trust = mayBeTrust && stale.isEmpty ? WorkspaceCommandRun.currentHostTrustReason() : nil
            // The project's own host from before the last update (main's
            // check) still names its pid when the scan found nothing.
            let stalePID = mayBeTrust && stale.isEmpty ? WorkspaceCommandRun.staleHostPID(project: launch.project) : nil
            // A box that stopped while starting says why in its own note.
            if BoxStartFailure.neverCheckedIn(error.message), let home,
               let reason = BoxStartFailureNote.read(home: home, project: launch.project, since: launchBegan) {
                let stopped = BoxStartFailure.stoppedWhileStarting(reason)
                try refuse(BoxStartFailure.said(stopped.refusal, again: again, agentStarted: finished.value,
                                                agent: launch.agentName.map(BoxStartSteps.agentLabel)),
                           detail: stopped.detail + (verbose ? BoxStartFailure.detail(error.message) : ""))
            }
            // A box already running agents that this start couldn't join.
            if opensNewBox == false, BoxStartFailure.couldNotJoin(error.message), let home,
               let busy = Self.busyBox(home: home, project: launch.project) {
                try refuse(BoxStartFailure.said(busy, again: again, agentStarted: finished.value,
                                                agent: launch.agentName.map(BoxStartSteps.agentLabel)),
                           detail: verbose ? BoxStartFailure.detail(error.message) : "")
            }
            let refusal = stale.isEmpty
                ? BoxStartFailure.refusal(error.message, hostTrustReason: trust, staleHostPID: stalePID)
                : BoxStartFailure.refusal(error.message, hostTrustReason: trust, staleHelpers: stale.count)
            // A box helper that quit early says why on a line of its own.
            let helperSaid = BoxStartFailure.helperSaid(error.message)
            try refuse(BoxStartFailure.said(refusal, again: again, agentStarted: finished.value,
                                            agent: launch.agentName.map(BoxStartSteps.agentLabel)),
                       detail: verbose ? BoxStartFailure.detail(error.message) : helperSaid)
        } catch {
            line.stop()
            // Anything else the start throws is still one line and one fix.
            try refuse(BoxStartFailure.said(BoxStartFailure.fallback, again: again, agentStarted: finished.value,
                                            agent: launch.agentName.map(BoxStartSteps.agentLabel)),
                       detail: verbose ? BoxStartFailure.detail(String(describing: error)) : nil)
        }
        comeHome(resumeHint, 0)
    }

    /// The machine, as `BoxPlan` reads it; nil when the current folder
    /// can no longer be resolved.
    static func live() -> BoxSurroundings? {
        let environment = CLIProcess.environment()
        guard var workingDirectory = workingDirectory(
            current: FileManager.default.currentDirectoryPath, shellPWD: environment["PWD"], resolve: canonical)
        else { return nil }
        let pathDirectories = (environment["PATH"] ?? "/usr/bin:/bin").split(separator: ":")
            .map(String.init).filter { $0.hasPrefix("/") && $0.contains("\0") == false }
        // The passwd home, as the workspace host reads it: `$HOME` can be
        // unset or point anywhere, and the home checks must not be skipped.
        let home = passwdHome()
        // A shell that was in the project when its box opened now sits in
        // the saved tree beside it. Read the open boxes only then.
        if workingDirectory.contains("/.rv-saved-"), let home {
            let open = listings(home: home).compactMap { box -> BoxPlan.SavedTree? in
                guard let source = BoxHomecomingSource.live(workspace: box.workspace) else { return nil }
                return BoxPlan.SavedTree(
                    project: source.project, savedRoot: canonical(source.savedRoot) ?? source.savedRoot)
            }
            if let project = BoxPlan.projectPath(forSavedPath: workingDirectory, openBoxes: open) {
                workingDirectory = project
            }
        }
        let canonicalHome = home.flatMap { canonical($0.rawValue) }
        let secrets = home.flatMap { home in
            try? SecretsConfiguration.load(configDirectory: RVPolicyPaths.configDirectory(home: home)).get()
        } ?? .empty
        return BoxSurroundings(
            workingDirectory: workingDirectory,
            home: canonicalHome,
            homeAliases: canonicalHome.map(homeAliases) ?? [],
            identity: identity,
            policy: WorkspaceTUICommand.loadResourceProfiles(home: home),
            secrets: secrets,
            hasGitEntry: { FileManager.default.fileExists(atPath: $0 + "/.git") },
            findOnPath: { name in
                for directory in pathDirectories {
                    let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                        .appendingPathComponent(name).path
                    var isDirectory: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory),
                        isDirectory.boolValue == false,
                        FileManager.default.isExecutableFile(atPath: candidate)
                    else { continue }
                    // argv[0] stays as PATH names it: version-manager shims
                    // (mise, volta, rustup) dispatch on it.
                    return BoxPathHit(path: candidate, resolved: canonical(candidate) ?? candidate)
                }
                return nil
            }
        )
    }

    /// Open workspaces and leftovers, with the walls their runtimes used.
    /// `memory` false skips the slow part, reading what each VM holds.
    static func listings(home: HomeDirectory, memory: Bool = true) -> [BoxListing] {
        let runtimeLog = RVPolicyPaths.configDirectory(home: home)
            .appendingPathComponent("runtime-sessions.jsonl", isDirectory: false)
        let runtimes = RuntimeSessionLog.records(at: runtimeLog).map { (workspace: $0.workspaceSession, backend: $0.backend) }
        let found = WorkspaceHosts.unclosedWorkspaces().compactMap { found -> BoxListing? in
            var workspace = found.workspace
            let state: BoxListing.State
            var runningNow: Int?
            var block: BoxListing.Block?
            switch found.attachment {
            case .live(let endpoint):
                state = .open
                workspace = endpoint.workspace
                runningNow = runtimesRunning(endpoint)
            case .starting: state = .starting
            case .orphaned, .staleEndpoint: state = .unfinished
            case .recovering: state = .recovering
            case .blocked(let why):
                state = .blocked
                block = why.reason == .missingVolume ? .lostDisk : .unsure
            case .absent, .unsupported: return nil
            }
            let configDirectory = RVPolicyPaths.configDirectory(home: home)
            let roster = BoxSharedBox.roster(configDirectory: configDirectory, project: found.project)
            let seats = roster?.seats ?? []
            let now = Date()
            var running = BoxRunNotes(configDirectory: configDirectory).live(in: found.project).map {
                BoxEndRender.Other(agent: $0.agent, place: $0.tty, seconds: now.timeIntervalSince($0.startedAt))
            }
            // Seats the notes don't name: stepped away, or started by an older rv.
            var named = running.map(\.agent)
            for seat in seats {
                if seat.detached {
                    running.append(.init(agent: seat.agent, place: "stepped away (Ctrl-] d)", seconds: nil))
                } else if let index = named.firstIndex(of: seat.agent) {
                    named.remove(at: index)
                } else {
                    running.append(.init(agent: seat.agent, place: nil, seconds: nil))
                }
            }
            return BoxListing(
                project: found.project, workspace: workspace, state: state, lastActive: found.recordedAt,
                walls: BoxListRender.walls(for: workspace, runtimes: runtimes), agents: seats, running: running,
                runningNow: runningNow.map { $0 + seats.filter(\.detached).count },
                restingSince: roster?.restingSince.map { Date(timeIntervalSince1970: $0) }, block: block)
        }
        let holds = BoxHelperProbe.vmHolds() ?? []
        // No box, no memory to look for in every app's VM.
        return withHolds(found, holds: holds, inUse: memory == false || (found.isEmpty && holds.isEmpty) ? [:] : BoxVMMemory.inUse())
    }

    /// Micro-VMs still on: their memory on their box's row, and a row of
    /// their own when the box itself ended (an older rv left the VM on).
    static func withHolds(_ boxes: [BoxListing], holds: [BoxVMHold], inUse: [String: Int] = [:]) -> [BoxListing] {
        var boxes = boxes
        var orphans: [String: [BoxVMHold]] = [:]
        for hold in holds {
            guard let workspace = hold.workspace else { continue }
            let folder = canonical(workspace) ?? workspace
            if let index = boxes.firstIndex(where: { $0.project == workspace || (canonical($0.project) ?? $0.project) == folder }) {
                boxes[index].holds.append(hold.pid)
            } else {
                orphans[workspace, default: []].append(hold)
            }
        }
        for (workspace, held) in orphans.sorted(by: { $0.key < $1.key }) {
            boxes.append(BoxListing(
                project: workspace, workspace: UUID(), state: .vmOnly, lastActive: Date(), walls: ["vm"],
                holds: held.map(\.pid)))
        }
        // What each VM really holds, read from its own process: one VM per
        // box, found by the box disk it has open.
        for index in boxes.indices { boxes[index].memoryInUseMiB = BoxVMMemory.of(boxes[index].project, in: inUse) }
        return boxes
    }

    /// The runtimes a live host runs now; nil when it won't say.
    static func runtimesRunning(_ endpoint: WorkspaceEndpoint) -> Int? {
        guard case .success(let client) = WorkspaceClient.connect(endpoint) else { return nil }
        defer { _ = client.detach() }
        guard case .success(let runtimes) = client.listRuntimes() else { return nil }
        return runtimes.filter(\.running).count
    }

    /// rv images mounted over folders with no host and no record: a box
    /// that died mid-start, which `listings` cannot see.
    static func strandedMounts() -> [StrandedBoxMount] {
        let disk = WorkspaceHosts.diskLeftovers()
        return disk.strandedMounts.compactMap { image in
            guard let folder = image.mountPoint,
                let mount = WorkspaceHosts.strandedMount(over: folder, disk: disk)
            else { return nil }
            return StrandedBoxMount(
                folder: folder, device: image.device ?? image.imagePath, restoresOnStart: mount.restoresOnStart)
        }
    }

    /// `strandedMounts`, asking `hdiutil` only when the kernel's own table
    /// shows a volume like rv's with no live box behind it.
    static func strandedNow() -> [StrandedBoxMount] {
        WorkspaceHosts.mayHaveStrandedMounts() ? strandedMounts() : []
    }
    #endif

    /// The home directory in the passwd entry, never `$HOME`.
    static func passwdHome() -> HomeDirectory? {
        guard let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir else { return nil }
        let home = String(cString: directory)
        guard home.hasPrefix("/") else { return nil }
        return HomeDirectory(validating: home)
    }

    /// Home's other spellings: on macOS, `/Users` is a firmlink into the
    /// Data volume, and `realpath` keeps whichever spelling it was given.
    static func homeAliases(_ home: String) -> [String] {
        let data = "/System/Volumes/Data" + home
        guard let homeID = identity(home), identity(data) == homeID else { return [] }
        return [data]
    }

    /// `stat(2)`'s device and inode: the same folder under any spelling.
    static func identity(_ path: String) -> FileIdentity? {
        guard path.contains("\0") == false else { return nil }
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return FileIdentity(device: UInt64(truncatingIfNeeded: info.st_dev), inode: UInt64(truncatingIfNeeded: info.st_ino))
    }

    /// `realpath(3)`: the path the workspace host and profiles use.
    /// The folder rv runs in. When a box start recovers a dead box, it
    /// unmounts the volume a shell may still be standing in. `getcwd` then
    /// fails for good in that shell, but its `$PWD` still names the
    /// project, so `rv box done` from the shell that ran `rv claude` works.
    ///
    /// A window that was in the project when a box opened follows the real
    /// folder as rv sets it aside (`.rv-saved-…`); its `$PWD` still names
    /// the project (Chris's ~/rv_test, 19 Dec), so rv works there instead.
    static func workingDirectory(
        current: String, shellPWD: String?, resolve: (String) -> String?
    ) -> String? {
        guard let here = resolve(current) else { return shellPWD.flatMap(resolve) }
        if isSetAside(here), let named = shellPWD.flatMap(resolve), isSetAside(named) == false { return named }
        return here
    }

    static func isSetAside(_ path: String) -> Bool {
        path.split(separator: "/").contains { $0.hasPrefix(".rv-saved-") }
    }

    static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.contains("\0") == false, let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The agents already in `project`'s box (not stepped away) that this
    /// start couldn't join: a seat no live `rv` claims is one whose window
    /// is gone (``BoxStartFailure/busyBox``).
    static func busyBox(home: String, project: String) -> BoxRefusal? {
        guard let validated = HomeDirectory(validating: home) else { return nil }
        let configDirectory = RVPolicyPaths.configDirectory(home: validated)
        let seats = BoxSharedBox.roster(configDirectory: configDirectory, project: project)?.seats ?? []
        let live = BoxRunNotes(configDirectory: configDirectory).live(in: project).filter { $0.pid != getpid() }
        var claimed = live.map(\.agent)
        var windowless: [String] = []
        for seat in seats where seat.detached == false {
            if let index = claimed.firstIndex(of: seat.agent) { claimed.remove(at: index) } else { windowless.append(seat.agent) }
        }
        return BoxStartFailure.busyBox(windowless: windowless, elsewhere: live.map { ($0.agent, $0.tty) })
    }

    static func refuse(_ refusal: BoxRefusal, detail: String? = nil) throws -> Never {
        writeRefusal(refusal)
        if let detail { writeStderr(detail) }
        throw ExitCode(refusal.exitCode)
    }

    static func writeRefusal(_ refusal: BoxRefusal) {
        writeStderr(refusal.text)
    }

    /// Glyphs are coloured only when stderr is a terminal (`BoxInk`).
    private static let stderrPalette = BoxInk.palette(
        isTerminal: isatty(STDERR_FILENO) == 1, environment: CLIProcess.environment())

    private static func writeStderr(_ text: String) {
        FileHandle.standardError.write(Data(BoxInk.paint(text, palette: stderrPalette).utf8))
    }

    /// Lines written while the agent's terminal is in raw mode, where a
    /// bare newline does not return to the first column.
    /// Raw mode is on once the agent has the terminal: lines end "\r\n".
    /// At a terminal the ✓ steps land one after another, a frame apart,
    /// as the mockup's do, never as one block.
    private static func writeTerminal(_ text: String, painted: Bool = false) {
        let shown = painted ? text : BoxInk.paint(text, palette: stderrPalette)
        let lines = shown.replacingOccurrences(of: "\r\n", with: "\n").split(separator: "\n", omittingEmptySubsequences: false)
        let staggered = isatty(STDERR_FILENO) == 1 && lines.count > 2
        for (index, line) in lines.enumerated() where index < lines.count - 1 || line.isEmpty == false {
            if staggered, index > 0 { usleep(useconds_t(InkMotion.frameNs / 1_000)) }
            let end = index < lines.count - 1 ? "\r\n" : ""
            FileHandle.standardError.write(Data((line + end).utf8))
        }
    }
}

extension HelpCatalog {
    static let box = HelpViewModel(
        title: "",
        blurb: "",
        sections: [
            HelpSection(heading: "Usage", rows: BoxCommand.usage),
            HelpSection(heading: "Flags", rows: BoxCommand.flags),
            HelpSection(heading: "Walls", rows: [
                HelpRow(name: "cage", description: "rv box's default with no flag. Seatbelt on the workspace host: starts at once, public HTTPS through rv, LAN closed"),
                HelpRow(name: "linux", description: "--linux: its own Linux kernel and no network card; public HTTPS through rv. rv claude, codex, agy and pi pick it when this Mac can run it"),
                HelpRow(name: "mac", description: "--mac: a whole macOS VM with no network card, cloned fresh for each run"),
            ]),
            HelpSection(heading: "Notes", rows: [
                HelpRow(name: "project", description: "The nearest folder at or above this one that holds .git, else this folder; never your home folder or one that holds it"),
                HelpRow(name: "start", description: "The box starts in the project root; a relative path you name is taken from this folder"),
                HelpRow(name: "writes", description: "Land when the box ends; rv undo in the folder takes them back"),
                HelpRow(name: "keys", description: "Only what the resource profile stages; rv init writes one for this project. With a profile staged, an agent found on PATH inside the project is refused"),
                HelpRow(name: "platform", description: "macOS only; on Linux rv box refuses rather than use a weaker wall"),
            ]),
        ],
        examples: ["rv box claude", "rv box --linux -- npm test", "rv box list", "rv box close", "rv box tidy"]
    )
}
