import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// Which story setup's screen tells (the approved install mockup, Chris,
/// 2026-12-11: sections fresh, noagents, upgrade, again and setup).
enum SetupStory: Equatable, Sendable {
    /// install.sh, first install: `Starting rvd`, `Finding your agents`,
    /// `Testing a stop`, the verdict, then next steps.
    case fresh
    /// install.sh swapped in a new version: `Restarting rvd`,
    /// `Checking your setup`, `Testing a stop`.
    case upgrade(from: String?)
    /// install.sh, same version again: one check, a line per thing put
    /// back, `Testing a stop`.
    case repair
    /// Plain `rv setup`: one check, a line per change, a verdict even when
    /// nothing changed.
    case check

    init(_ kind: SetupCeremonyKind) {
        switch kind {
        case .install: self = .fresh
        case .upgrade(let from): self = .upgrade(from: from)
        case .repair, .rollback: self = .repair
        case .setup: self = .check
        }
    }

    /// One spinner covers starting rvd and checking the agents.
    var checksAll: Bool {
        switch self {
        case .repair, .check: true
        case .fresh, .upgrade: false
        }
    }

    var runsTestStop: Bool { self != .check }
}

/// Words and timings of setup's screen, one owner.
enum SetupScreenWords {
    static let startingRvd = "Starting rvd"
    static let restartingRvd = "Restarting rvd"
    static let findingAgents = "Finding your agents"
    static let checkingSetup = "Checking your setup"
    static let checkingMac = "Checking rv on this Mac"
    static let checkingMachine = "Checking rv on this machine"
    static let testingStop = "Testing a stop"
    static let analyticsNote = "Anonymized analytics on · opt out: "
    static let analyticsOptOut = "rv analytics off"

    /// Least time each spinner shows (the mockup's own pacing), so a fast
    /// step still reads as a step and never flashes past.
    static let rvdMinimumNs: UInt64 = 1_200_000_000
    static let agentsMinimumNs: UInt64 = 800_000_000
    static let checkMinimumNs: UInt64 = 1_000_000_000
    static let carriedOverMinimumNs: UInt64 = 700_000_000
    static let testStopMinimumNs: UInt64 = 700_000_000
    static let provingMinimumNs: UInt64 = 600_000_000
    /// The proof card stays on screen this long so it can be read (B1).
    static let cardHoldNs: UInt64 = 2_000_000_000
    static let gettingBoxParts = "Getting box parts"
    static let proving = "Proving it"
    static let lookingForKept = "Looking for what you kept"

    /// `you left 9 days ago`, `you left yesterday`, `you left today`.
    static func left(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return "you left today"
        case 1: return "you left yesterday"
        default: return "you left \(days) days ago"
        }
    }
    static let provingLead = "Proving it. The installer asks, the way an agent would:"

    /// `this Mac` on macOS, `this machine` elsewhere.
    static var machine: String {
#if os(macOS)
        "this Mac"
#else
        "this machine"
#endif
    }

    static var checking: String {
#if os(macOS)
        checkingMac
#else
        checkingMachine
#endif
    }

    static func agents(_ count: Int) -> String {
        count == 1 ? "1 agent" : "\(count) agents"
    }

    /// `Claude · Codex · Cursor · OpenCode`, by name; within `width`
    /// characters (0: any) the tail becomes `+3 more`.
    static func names(_ hosts: [HookHost], width: Int = 0) -> String {
        let all = sorted(hosts).map(\.displayName)
        let full = all.joined(separator: " · ")
        guard width > 0, full.count > width else { return full }
        for shown in stride(from: all.count - 1, through: 1, by: -1) {
            let text = all.prefix(shown).joined(separator: " · ") + " +\(all.count - shown) more"
            if text.count <= width { return text }
        }
        return agents(all.count)
    }

    static func sorted(_ hosts: [HookHost]) -> [HookHost] {
        hosts.sorted { $0.displayName.lowercased() < $1.displayName.lowercased() }
    }

    /// `rv guards Claude, Codex, Cursor and 7 more as soon as you install one`.
    static var guardsWhenInstalled: String {
        let named = [HookHost.claude, .codex, .cursor]
        let more = HookHost.setupSlotOrder.count - named.count
        return "rv guards \(named.map(\.displayName).joined(separator: ", ")) and \(more) more as soon as you install one"
    }

    static let untouched = "Your agents are untouched: rv didn't change their settings."

    /// The one-time step an agent asks for after rv's hook is written.
    static func manualStep(_ host: HookHost) -> String? {
        switch host {
        case .codex: "Codex asks once: in Codex, type /hooks and trust rv"
        case .grok: "Grok asks once: in Grok, type /hooks and reload rv's hook"
        default: nil
        }
    }

    /// `~/.claude/settings.json` for a path under HOME.
    static func tilde(_ path: String, home: String) -> String {
        guard path.hasPrefix(home + "/") else { return path }
        return "~" + path.dropFirst(home.count)
    }

    /// `today at 00:00`, `yesterday at 09:12`, `on 21 Nov at 18:40`.
    static func when(_ date: Date, now: Date, calendar: Calendar = .current) -> String {
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.timeZone = calendar.timeZone
        time.dateFormat = "HH:mm"
        let clock = time.string(from: date)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(clock)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday)
        {
            return "yesterday at \(clock)"
        }
        return "on \(day(date, calendar: calendar)) at \(clock)"
    }

    /// `21 Nov`.
    static func day(_ date: Date, calendar: Calendar = .current) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = calendar.timeZone
        format.dateFormat = "d MMM"
        return format.string(from: date)
    }
}

/// One thing setup changed (or could not), shown as its own line.
enum SetupChange: Equatable, Sendable {
    /// An agent rv had never guarded, guarded now.
    case newAgent(HookHost)
    /// rv guarded it last time; its hook was gone and is back. `why` is the
    /// grey line under it, when known.
    case putBack(HookHost, why: String?)
    /// rv's hook was there but damaged; rewritten.
    case fixed(HookHost)
    /// rv's hook was rewritten to this version's (plain setup only).
    case updated(HookHost)

    var host: HookHost {
        switch self {
        case .newAgent(let host), .putBack(let host, _), .fixed(let host), .updated(let host): host
        }
    }

    /// `off`: why the agent doesn't ask rv yet, when it doesn't.
    func words(off: HookOff?) -> String {
        switch self {
        case .newAgent(let host): "New agent: \(host.displayName), \(off == nil ? "now guarded" : "not guarded yet")"
        case .putBack(let host, _): "Put back \(host.displayName)'s hook"
        case .fixed(let host): "Fixed \(host.displayName)'s hook"
        case .updated(let host): "Updated \(host.displayName)'s hook"
        }
    }
}

/// What setup found and did, read once after it ran. Pure inputs for the
/// screen; `SetupScreen` paints them.
struct SetupFindings: Equatable, Sendable {
    /// rv's hook is in place now.
    var guarded: [HookHost]
    /// Another tool's file sits where rv's hook goes; never replaced
    /// without `--force`.
    var occupied: [HookHost]
    /// Installed but left unguarded because its hook needs an interpreter
    /// that does not run (stderr names it).
    var unrunnable: [HookHost]
    /// rv wrote these agents' hooks this run.
    var wrote: Set<HookHost>
    /// Of those, the ones whose hook is new or changed on disk: an agent
    /// that trusts hooks by content asks again only for these. nil: not
    /// known, so every written one.
    var changedOnDisk: Set<HookHost>? = nil
    var changes: [SetupChange]
    /// rv's hook is in place, and the agent's own settings keep it from
    /// running. Not in `guarded`, nor in `occupied`.
    var notAsking: [HookHost: HookOff] = [:]
    /// Agents that say they run rv's hook.
    var asking: Set<HookHost> = []

    /// Agents rv should be guarding: the ones the person did not turn off.
    var expected: Int { guarded.count + notAsking.count + occupied.count + unrunnable.count }
    var partial: Bool { guarded.count < expected }
    /// rv's hook is in place, whether or not the agent runs it: the next run
    /// may call one of these lost.
    var wired: Set<HookHost> { Set(guarded).union(notAsking.keys) }

    /// Compares what was there before with what setup left. `recorded` is
    /// the last run's `GuardedAgents`; nil means no record (an older rv,
    /// or the first run), so nothing reads as lost.
    static func make(
        before: HostAdapterInstallationSnapshot,
        report: SetupReport,
        recorded: Set<HookHost>?,
        story: SetupStory,
        layout: OwnedPaths,
        hookFiles: [HookHost: Date?],
        now: Date
    ) -> SetupFindings {
        let slots = report.slots
        let wired = HookHost.setupSlotOrder.filter { slots.kind(for: $0) == .wired }
        let notAsking = report.notAsking
        let unrunnable = report.unwiredForMissingInterpreter.values.flatMap { $0 }
        var changes: [SetupChange] = []
        for host in SetupScreenWords.sorted(wired) where slots.wrote.contains(host) {
            let wasRecorded = recorded?.contains(host) ?? false
            switch before.state(for: host) {
            case .absentFile, .missing:
                if wasRecorded {
                    changes.append(.putBack(host, why: lostReason(host, layout: layout, modified: hookFiles[host], now: now)))
                } else if story != .fresh {
                    changes.append(.newAgent(host))
                }
            case .broken:
                changes.append(wasRecorded ? .putBack(host, why: nil) : .fixed(host))
            case .occupied:
                changes.append(.fixed(host))
            case .wired:
                if story == .check || story == .repair { changes.append(.updated(host)) }
            }
        }
        // New agents first, then hooks put back, as the mockup orders them.
        let order: (SetupChange) -> Int = {
            switch $0 {
            case .newAgent: 0
            case .putBack: 1
            case .fixed: 2
            case .updated: 3
            }
        }
        changes.sort { order($0) < order($1) }
        return SetupFindings(
            guarded: wired.filter { notAsking[$0] == nil }, occupied: slots.occupied.filter { notAsking[$0] == nil },
            unrunnable: unrunnable, wrote: slots.wrote, changes: changes, notAsking: notAsking,
            asking: Set(report.uses.filter { $0.value == .on }.keys))
    }

    /// Each agent's hook file before setup ran: its modification time, nil
    /// inside when it was not there. Read before setup writes anything, so
    /// a lost hook's reason is the file as the person's tool left it.
    static func hookFiles(layout: OwnedPaths, files: FileOps) -> [HookHost: Date?] {
        var found: [HookHost: Date?] = [:]
        for host in HookHost.setupSlotOrder {
            let path = layout.hostAdapter(for: host).destination
            guard files.fileExists(path) else {
                found[host] = .some(nil)
                continue
            }
            if let modified = (try? files.fileManager.attributesOfItem(atPath: path))?[.modificationDate] as? Date {
                found[host] = .some(modified)
            }
        }
        return found
    }

    /// `~/.claude/settings.json was rewritten today at 00:00 and lost it`;
    /// `modified` is the file's time before setup (nil inside: it was
    /// gone). Nil when unknown.
    static func lostReason(_ host: HookHost, layout: OwnedPaths, modified: Date??, now: Date) -> String? {
        let shown = SetupScreenWords.tilde(layout.hostAdapter(for: host).destination, home: layout.home.rawValue)
        guard let modified else { return nil }
        guard let modified else { return "\(shown) was deleted" }
        return "\(shown) was rewritten \(SetupScreenWords.when(modified, now: now)) and lost it"
    }
}

/// Paints `rv setup`'s screen with `InkSteps`, live while setup runs: the
/// spinner for each phase starts when the phase starts and turns into its
/// line when it ends. With motion off the same lines arrive finished.
struct SetupScreen: SetupPhases {
    var steps: InkSteps
    let story: SetupStory
    /// What install.sh painted before rv took the screen (its header and
    /// the guard download's step), so the steps fold over that step too
    /// and the header can take its pill. nil: rv painted everything.
    var painted: InstallPainted? = nil
    /// install.sh drew its guard step above rv's first line (in a pipe too).
    var fromInstaller = false
    /// Steps install.sh finished above rv's first line (an upgrade's
    /// guard, rehearsal and switch), so the fold counts them.
    var installSteps = 0
    /// Answers the upgrade's rehearsal found changed.
    var changedAnswers = 0
    /// The test stop's card facts, for the folded verdict's grey line.
    var proven: (harm: String?, ms: Int?)? = nil
    /// A plain uninstall left a note and kept the data: this install is a
    /// coming back (bold pass B12).
    var returning: LeftNote? = nil
    /// Show the one-line analytics note before the next step
    /// (`AnalyticsNotice.setupNoteDue`): a fresh install, or the upgrade
    /// that first sends anything.
    var analyticsNote = false
    /// Whether this run printed it, so setup marks it shown.
    private(set) var analyticsNoteShown = false
    /// rv's version, for an upgrade's lines.
    let version: String
    /// The test stop rvd runs, or nil when this run has no rvd to ask.
    var serviceFailure: SetupError?
    /// The run's rvd log's last line, read only when rvd did not answer.
    var rvdSaid: () -> String? = { nil }

    var ink: Ink { steps.ink }

    // MARK: SetupPhases

    mutating func serviceStarting() {
        switch story {
        case .fresh:
            // Four steps fold into the verdict: the guard install.sh got,
            // rvd, the agents, the proof (bold pass B1, B2). Without the
            // installer, three.
            steps.beginGroup(
                steps: (fromInstaller ? 4 : 3) + (returning == nil ? 0 : 1), extraRows: painted?.stepRows ?? 0,
                secondsAgo: painted?.startedAt.map { Date().timeIntervalSince($0) } ?? 0)
            if let returning {
                steps.begin(SetupScreenWords.lookingForKept)
                let left = SetupScreenWords.left(returning.leftAt, now: Date())
                steps.finish(minimum: SetupScreenWords.rvdMinimumNs) { _ in .done(Self.column("Found what you kept"), detail: left) }
                if let kept = returning.kept, kept.isEmpty == false {
                    steps.line(steps.margin + "    " + ink.detail(kept), pause: 400_000_000)
                }
            }
            steps.begin(SetupScreenWords.startingRvd)
        case .upgrade:
            if fromInstaller {
                // install.sh's steps and rv's three fold into one verdict.
                steps.beginGroup(
                    steps: installSteps + 3, extraRows: painted?.stepRows ?? 0,
                    secondsAgo: painted?.startedAt.map { Date().timeIntervalSince($0) } ?? 0,
                    priorSteps: installSteps)
            }
            steps.begin(SetupScreenWords.restartingRvd)
        case .repair, .check: steps.begin(SetupScreenWords.checking)
        }
    }

    /// Bold look: a finished step's words sit in the 24-wide column.
    private var columned: Bool {
        switch story {
        case .fresh: true
        case .upgrade: fromInstaller
        case .repair, .check: false
        }
    }

    mutating func serviceEnded(_ failure: SetupError?) {
        serviceFailure = failure
        let minimum = story.checksAll ? SetupScreenWords.checkMinimumNs : SetupScreenWords.rvdMinimumNs
        guard let failure else {
            // A check's spinner runs on through the agents.
            guard story.checksAll == false else { return }
            let answering = story.upgradeVersion(version).map { "rvd \($0) is answering" } ?? "rvd is answering"
            let shown = columned ? SetupScreen.column(answering) : answering
            steps.finish(minimum: minimum) { .done(shown, detail: Ink.worthTiming($0)) }
            return
        }
        steps.dropGroup()
        guard failure.rvdDidNotAnswer else {
            steps.finish(minimum: minimum) { _ in .stopped("rvd didn't start") }
            return
        }
        let rvd = story.upgradeVersion(version).map { "rvd \($0)" } ?? "rvd"
        let seconds = Int(ServiceReadiness.deadline)
        steps.finish(minimum: minimum) { _ in .stopped("\(rvd) didn't answer in \(seconds)s") }
        steps.detail(SetupScreenWords.untouched)
        if let said = rvdSaid() {
            steps.detail("rvd said: \(said)")
        }
        steps.line()
        steps.line(ink.hint("Find out why and fix it:", command: "rv doctor"))
    }

    mutating func agentsStarting() {
        switch story {
        case .fresh: steps.begin(SetupScreenWords.findingAgents)
        case .upgrade: steps.begin(SetupScreenWords.checkingSetup)
        case .repair, .check: break
        }
    }

    // MARK: After setup ran

    /// setup threw after the service step: end whatever spinner is open.
    mutating func failed() {
        steps.dropGroup()
        guard steps.stepOpen else { return }
        steps.finish(minimum: 0) { _ in .stopped("rv couldn't guard your agents") }
    }

    /// The agents step's line, the change lines, and for a check with
    /// nothing to change the verdict itself. Returns true when that verdict
    /// was already painted.
    mutating func agentsFound(_ findings: SetupFindings, summary: String?) -> Bool {
        switch story {
        case .fresh:
            if findings.expected == 0 {
                steps.finish(minimum: SetupScreenWords.agentsMinimumNs) {
                    .done("No agents on \(SetupScreenWords.machine) yet", detail: Ink.worthTiming($0))
                }
                steps.detail(SetupScreenWords.guardsWhenInstalled)
            } else {
                let count = findings.guarded.count
                // The names fit beside the column on one row (margin, glyph, column).
                let room = steps.columns > 0 ? steps.columns - steps.margin.count - 2 - 24 - 1 : 0
                let names = findings.guarded.isEmpty ? nil : SetupScreenWords.names(findings.guarded, width: room > 0 ? max(room, 12) : 0)
                steps.finish(minimum: SetupScreenWords.agentsMinimumNs) { _ in
                    .done(SetupScreen.column("Guarding \(SetupScreenWords.agents(count))"), detail: names)
                }
            }
        case .upgrade:
            let carried = columned ? SetupScreen.column("Everything carried over") : "Everything carried over"
            steps.finish(minimum: SetupScreenWords.carriedOverMinimumNs) {
                .done(carried, detail: Ink.worthTiming($0))
            }
            if let summary { steps.detail(summary) }
        case .repair, .check:
            let quiet = story == .check && findings.changes.isEmpty && findings.partial == false
            if quiet {
                // One line: it is the verdict, so it shimmers.
                var seconds = 0.0
                steps.finish(minimum: SetupScreenWords.checkMinimumNs) { seconds = $0; return .none }
                let words = findings.expected == 0
                    ? "Nothing to change. rv is ready, with no agents on \(SetupScreenWords.machine) yet"
                    : "Nothing to change. rv is guarding \(SetupScreenWords.agents(findings.guarded.count))"
                steps.verdict("\(ink.done) \(words)\(ink.timingIfWorthIt(seconds).map { " " + $0 } ?? "")")
                return true
            }
            let checked = findings.expected == 0
                ? "Checked rvd, no agents yet"
                : "Checked rvd and \(SetupScreenWords.agents(findings.expected))"
            steps.finish(minimum: SetupScreenWords.checkMinimumNs) { .done(checked, detail: Ink.worthTiming($0)) }
        }
        for change in findings.changes {
            let off = findings.notAsking[change.host]
            let words = change.words(off: off)
            if case .newAgent = change, off != nil {
                steps.line("\(ink.watched) \(words)")
            } else {
                steps.line(ink.doneLine(words))
            }
            if case .putBack(_, let why?) = change { steps.detail(why) }
        }
        for host in SetupScreenWords.sorted(findings.occupied) {
            steps.line("\(ink.watched) \(host.displayName): another tool owns its hook")
            steps.line("  \(ink.detail("Replace it with rv's:")) \(ink.command("rv setup --force"))")
        }
        return false
    }

    /// `Testing a stop`. Returns false when rv let it through (fail closed).
    /// `observing`: guard.mode is observe, so rv logs what it would stop
    /// instead of stopping it; the line says so rather than claim a stop.
    mutating func testStop(observing: Bool = false, _ proof: () -> SetupProofOutcome) -> Bool {
        if story == .fresh, observing == false, returning == nil {
            return provingIt(proof)
        }
        steps.begin(SetupScreenWords.testingStop)
        let outcome = proof()
        switch outcome {
        case .stopped(let harm, let ms) where story.upgradeVersion(version) != nil && fromInstaller && observing == false:
            // `✓ Test stop  rm -rf ~ stopped by 0.3.3 in 3 ms` (bold pass B11).
            proven = (harm, ms)
            let took = "\(SetupProof.command) stopped by \(version)" + (ms.map { " in \($0) ms" } ?? " before it ran")
            steps.finish(minimum: SetupScreenWords.testStopMinimumNs) { _ in .done(Self.column("Test stop"), detail: took) }
            return true
        case .stopped(let harm, let ms) where story == .fresh && returning != nil && observing == false:
            // Coming back keeps the one-line test stop (B1, B12).
            proven = (harm, ms)
            let took = "\(SetupProof.command) stopped" + (ms.map { " in \($0) ms" } ?? " before it ran")
            steps.finish(minimum: SetupScreenWords.testStopMinimumNs) { _ in .done(Self.column("Test stop"), detail: took) }
            return true
        case .stopped:
            let words = observing
                ? "rv would stop a test \(SetupProof.command) (observe mode logs it instead)"
                : "Stopped a test \(SetupProof.command) before it ran"
            steps.finish(minimum: SetupScreenWords.testStopMinimumNs) { .done(words, detail: Ink.worthTiming($0)) }
            return true
        case .letThrough:
            steps.finish(minimum: SetupScreenWords.testStopMinimumNs) { _ in
                .stopped("rv let a test \(SetupProof.command) through")
            }
            steps.dropGroup()
            steps.line()
            steps.line(ink.hint("", command: "rv doctor"))
            return false
        case .noAnswer:
            steps.finish(minimum: SetupScreenWords.testStopMinimumNs) { _ in .watched("Couldn't run the test stop") }
            steps.dropGroup()
            steps.line(ink.hint("", command: "rv doctor"))
            return true
        }
    }

    /// The install's proof (bold pass B1): the installer asks about
    /// `rm -rf ~` the way an agent would, and rv's real stop card stays on
    /// screen for two seconds before it folds into the verdict. Returns
    /// false when rv let it through (fail closed).
    mutating func provingIt(_ proof: () -> SetupProofOutcome) -> Bool {
        steps.begin(SetupScreenWords.proving)
        let outcome = proof()
        switch outcome {
        case .stopped(let harm, let ms):
            proven = (harm, ms)
            let lead = steps.margin + ink.detail(SetupScreenWords.provingLead)
            steps.finish(minimum: SetupScreenWords.provingMinimumNs) { _ in .plain(lead) }
            steps.line()
            let margin = steps.margin
            steps.line(margin + ink.bar(.bad, ink.pill(.stopped) + "  " + ink.name(SetupProof.command)), pause: 260_000_000)
            steps.line(margin + ink.bar(.bad, harm ?? "rv stops it before it runs"), pause: 160_000_000)
            let took = ms.map { "stopped in \($0) ms, before it ran" } ?? "stopped before it ran"
            steps.line(margin + ink.bar(.bad, ink.detail(took + " · nothing was touched")), pause: 0)
            steps.hold(ns: SetupScreenWords.cardHoldNs)
            return true
        case .letThrough:
            steps.finish(minimum: SetupScreenWords.provingMinimumNs) { _ in
                .stopped("rv let a test \(SetupProof.command) through")
            }
            steps.dropGroup()
            steps.line()
            steps.line(ink.hint("", command: "rv doctor"))
            return false
        case .noAnswer:
            steps.finish(minimum: SetupScreenWords.provingMinimumNs) { _ in .watched("Couldn't run the test stop") }
            steps.dropGroup()
            steps.line(ink.hint("", command: "rv doctor"))
            return true
        }
    }

    /// `✓ rv is guarding this Mac  4 steps [4.1s]`: the install's steps,
    /// card and all, fold into one line that shimmers once, with what was
    /// proven in grey under it; the header takes its ON pill.
    mutating func freshVerdict(_ findings: SetupFindings) {
        var what: String
        if findings.expected == 0 {
            what = "rv is ready"
        } else if findings.partial {
            what = "rv is guarding \(findings.guarded.count) of \(SetupScreenWords.agents(findings.expected))"
        } else {
            what = "rv is guarding \(SetupScreenWords.machine)"
        }
        var detail: [String] = []
        if let returning {
            if findings.expected > 0, findings.partial == false { what = "Welcome back. " + what }
            if let kept = returning.kept, kept.isEmpty == false { detail.append(kept + ", as you left them") }
        } else {
            if findings.guarded.isEmpty == false { detail.append(SetupScreenWords.agents(findings.guarded.count)) }
            if let proven {
                detail.append("stopped a test \(SetupProof.command)" + (proven.ms.map { " in \($0) ms" } ?? "") + ", before it ran")
            }
        }
        let notify = "Guarding \(SetupScreenWords.machine)"
            + (findings.guarded.isEmpty ? "" : " · " + SetupScreenWords.agents(findings.guarded.count))
        steps.foldGroup(what, detail: detail.isEmpty ? nil : detail.joined(separator: " · "), notify: notify)
        if let painted, painted.headerRows > 0 {
            // The fold took install.sh's guard step off the screen too.
            steps.rewrite(
                rowsUp: painted.headerRows - painted.stepRows + steps.rowsWritten, painted.header(ink: ink, pill: .on))
        }
    }

    /// `✓ rv 0.3.3 is guarding this Mac  6 steps [9.2s]`: an upgrade's
    /// steps, install.sh's included, fold into one line with what carried
    /// over in grey under it; the header takes its ON pill.
    mutating func upgradeVerdict(_ findings: SetupFindings, summary: String?) {
        var what = "rv \(version) is guarding \(SetupScreenWords.machine)"
        if findings.expected == 0 {
            what = "rv \(version) is ready"
        } else if findings.partial {
            what = "rv \(version) is guarding \(findings.guarded.count) of \(SetupScreenWords.agents(findings.expected))"
        }
        var detail: [String] = []
        if let summary, summary.isEmpty == false { detail.append(summary) }
        if changedAnswers > 0 {
            detail.append(changedAnswers == 1 ? "1 answer changed" : "\(changedAnswers) answers changed")
        }
        let notify = "Guarding \(SetupScreenWords.machine) · rv \(version)"
        steps.foldGroup(what, detail: detail.isEmpty ? nil : detail.joined(separator: " · "), notify: notify)
        if let painted, painted.headerRows > 0 {
            steps.rewrite(
                rowsUp: painted.headerRows - painted.stepRows + steps.rowsWritten, painted.header(ink: ink, pill: .on))
        }
    }

    /// `✓ Boxes are ready  115 MB · fetched while you read [2.4s]`: the
    /// box parts install.sh fetched while the guard was proven (B2). Waits
    /// for its job, at most `limit` seconds.
    mutating func boxParts(_ parts: InstallBoxParts, limit: Double = 600, poll: () -> Void = { Thread.sleep(forTimeInterval: 0.08) }) {
        steps.line()
        steps.beginProgress(SetupScreenWords.gettingBoxParts) { parts.progress() }
        let started = Date()
        var status = parts.status()
        while status == nil, Date().timeIntervalSince(started) < limit {
            poll()
            status = parts.status()
        }
        let ink = self.ink
        steps.finish(minimum: SetupScreenWords.provingMinimumNs) { _ in
            switch status {
            case .ready(let bytes, let seconds)?:
                let time = Ink.worthTiming(seconds).map { " " + $0 } ?? ""
                return .done(
                    Self.column("Boxes are ready"),
                    detail: "\(InkSteps.megabytes(bytes)) MB · fetched while you read\(time)")
            case .failed?:
                return .watched("Couldn't get the box parts  " + ink.detail("the guard is on; boxes need them"))
            case nil:
                return .watched("Box parts are still on their way  " + ink.detail("they land before the installer ends"))
            }
        }
        if case .failed? = status {
            steps.line(ink.hint("Get them:", command: "curl -fsSL rykanv.com/install | sh"))
        }
    }

    /// The end of a fresh install (B2, B3, B14): what was found, each with
    /// its command, the take-back promise, and exactly one next step.
    mutating func freshEnd(found: SetupFound, things: Int?, newTab: Bool, findings: SetupFindings) {
        manualSteps(findings, wrote: findings.changedOnDisk ?? findings.wrote)
        let lines = found.lines(ink: ink, returning: returning != nil)
        if lines.isEmpty == false {
            steps.line()
            for line in lines { steps.line(steps.margin + line) }
        }
        if let things, things > 0 {
            steps.line()
            steps.line(steps.margin + ink.detail("rv put \(things == 1 ? "1 thing" : "\(things) things") on \(SetupScreenWords.machine) and can take every one back."))
        }
        analyticsNoteLine()
        steps.line()
        steps.line(ink.hint(newTab ? "Open a new tab, then:" : "Start an agent in its own box:", command: "rv claude"))
    }

    /// `Anonymized analytics on · opt out: rv analytics off`, dim, once
    /// per install (Chris approved the one-line mockup, 2026-12-22).
    mutating func analyticsNoteLine() {
        guard analyticsNote, analyticsNoteShown == false else { return }
        analyticsNoteShown = true
        steps.line()
        steps.line(steps.margin + ink.detail(SetupScreenWords.analyticsNote) + ink.command(SetupScreenWords.analyticsOptOut))
    }

    /// Step words sit in one column so their grey details line up.
    static func column(_ words: String) -> String {
        words.count >= 23 ? words : words.padding(toLength: 23, withPad: " ", startingAt: 0)
    }

    /// `◆ rv is guarding this Mac [5.4s]`, shimmering once.
    mutating func verdict(_ findings: SetupFindings, seconds: Double) {
        let who = story.verdictVersion(version).map { "rv \($0)" } ?? "rv"
        let what: String
        var state: Verdict? = .on
        if findings.expected == 0 {
            state = nil
            what = "is ready"
        } else if findings.partial {
            state = .watching
            what = "is guarding \(findings.guarded.count) of \(SetupScreenWords.agents(findings.expected))"
        } else {
            what = "is guarding \(SetupScreenWords.machine)"
        }
        if story != .check || findings.changes.isEmpty == false || findings.partial { steps.line() }
        steps.verdict("\(ink.brand(state)) \(ink.name(who)) \(what)\(ink.timingIfWorthIt(seconds).map { " " + $0 } ?? "")")
    }

    /// `◐ Watch mode is gone. …` with its grey line: a stored watch mode
    /// was moved to the one posture, or `--observe` asked for it.
    mutating func watchModeGone() {
        steps.line()
        steps.line("\(ink.watched) \(SetupRun.watchModeGone)")
        steps.line("  \(ink.detail(SetupRun.watchModeGoneDetail))")
    }

    /// `rv observe on` outlives a setup: the verdict above says rv is on,
    /// so this says that nothing stops yet, and the way back.
    mutating func stillObserving() {
        steps.line()
        steps.line("\(ink.watched) rv is observing: every command runs, and rv log lists what it would stop")
        steps.line(ink.hint("Guard again:", command: ObserveRun.offCommand))
    }

    /// One amber line per agent that waits for the person: what the agent
    /// itself said keeps rv out, else the step its kind is known to ask for
    /// after a new hook.
    private mutating func manualSteps(_ findings: SetupFindings, wrote: Set<HookHost>) {
        let hosts = SetupScreenWords.sorted(Array(wrote.subtracting(findings.asking).union(findings.notAsking.keys)))
        let lines = hosts.compactMap { host in
            findings.notAsking[host].map { HookOffWords.closingLine(host, $0) } ?? SetupScreenWords.manualStep(host)
        }
        guard lines.isEmpty == false else { return }
        steps.line()
        for line in lines { steps.line("\(ink.watched) \(line.replacingOccurrences(of: "/hooks", with: ink.command("/hooks")))") }
    }

    /// Amber one-time steps (Codex's trust), then the next steps.
    mutating func after(_ findings: SetupFindings) {
        if story == .check, findings.changes.isEmpty == false || findings.partial {
            steps.line(ink.hint("Every agent:", command: "rv setup --details"))
        }
        // An upgrade from the installer asks only where a hook file changed.
        let asked = columned && story != .fresh ? (findings.changedOnDisk ?? findings.wrote) : findings.wrote
        manualSteps(findings, wrote: asked)
        var next: [String] = []
        switch story {
        case .fresh:
            if findings.expected == 0 {
                next = [ink.hint("Start Claude in its own box, nothing else to install:", command: "rv claude")]
            } else {
                next = [
                    ink.hint("Start Claude in its own box:", command: "rv claude"),
                    ink.hint("Keep a key away from agents:", command: "rv keys add"),
                ]
            }
        case .upgrade:
            next = fromInstaller
                ? [ink.hint("Changed your mind:", command: "rv upgrade --undo")]
                : [ink.hint("What's new:", command: "rykanv.com/changelog#\(version)")]
        case .repair:
            break
        case .check:
            break
        }
        if next.isEmpty == false {
            steps.line()
            for line in next { steps.line(line) }
        }
    }
}

extension SetupStory {
    /// The version an upgrade's rvd line names.
    func upgradeVersion(_ version: String) -> String? {
        if case .upgrade = self { return version }
        return nil
    }

    /// The version the verdict names: after the installer changed or
    /// checked the version.
    func verdictVersion(_ version: String) -> String? {
        switch self {
        case .upgrade, .repair: version
        case .fresh, .check: nil
        }
    }
}

extension SetupError {
    /// rvd was started but never answered within the deadline (or, after an
    /// upgrade, only the old rvd did). install.sh rolls an upgrade back on it.
    var rvdDidNotAnswer: Bool {
        switch self {
        case .serviceNotAnswering, .directRvdNotAnswering: true
        case .serviceDown(let cause, _, _): cause.rvdDidNotAnswer
        default: false
        }
    }
}
