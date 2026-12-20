#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVFileStore
import RVHistory
import RVPolicy
import RVPresentation
import RVService
import RVTheme

/// `rv auto on|off` (Chris, 18 Dec 2026; mockup
/// https://claude.ai/artifact/AS6FMaqvkJC2gZtxqsKrGE, agreed "as shown"):
/// one word for the on-device judge (Laya). With auto on, rv's model also
/// checks what the rules let through and stops what it scores as risky.
///
/// The switch is `judge.mode` in `config.json`, the key that always worked:
/// on writes `live`, off writes `off`. On only adds stops, so it needs no
/// owner check; off takes Touch ID or the password at a terminal, so an
/// agent the judge stopped cannot turn it off. `shadow` has no word: a
/// hand-written shadow shows as "watching only".
enum AutoRun {
    enum State: String, Encodable, Equatable, Sendable {
        case off, watching, on
    }

    struct StatusDocument: Encodable, Equatable {
        let schema = "rv.auto.v1"
        let state: State
        var supported = true
        var since: String? = nil
        var checked: Int? = nil
        var stopped: Int? = nil
    }

    /// What `rv auto` reads and calls; live in `World.live`, fakes in tests.
    struct World {
        var home: HomeDirectory
        /// macOS with `rv-judge` installed beside rvd: the judge can run here.
        var supported: Bool
        var health: @Sendable (GuardConfig) -> JudgeRuntime.BundleHealth
        var fetch: JudgeModelFetch
        /// One evaluation through rvd (`AutoProbe.live`).
        var ask: @Sendable () async -> EvaluationResult?
        var probeBudget: Duration = AutoProbe.budget
        /// `rv observe on` holds: auto stops log as would-stops.
        var observing: Bool
        var now: @Sendable () -> Date = { Date() }
        var timeZone = TimeZone.current

        var store: HostModeStore { HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: home)) }
    }

    static let onCommand = "rv auto on"
    static let offCommand = "rv auto off"
    static let shownStops = 5

    static func state(_ config: GuardConfig) -> State {
        switch config.judgeMode {
        case .live?: .on
        case .shadow?: .watching
        case .off?, nil: .off
        }
    }

    // MARK: Status

    /// Bare `rv auto`: a question, never a change. Prose fits `width`.
    static func status(_ world: World, ink: Ink, json: Bool, width: Int = 80) -> SetupOutcome {
        let config = GuardConfig.read(home: world.home)
        let state = state(config)
        let now = world.now()
        guard world.supported else {
            if json { return document(StatusDocument(state: state, supported: false)) }
            let screen = Screen([.header("auto", pill: .off), .gap, .raw(unsupported(ink).trimmingCharacters(in: .newlines))])
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        }
        switch state {
        case .off:
            if json { return document(StatusDocument(state: .off)) }
            let model: String
            if case .ok = world.health(liveConfig(config)) {
                model = "\(JudgeModelPins.displayName) · on this Mac · nothing leaves it"
            } else {
                model = "\(JudgeModelPins.displayName) · not on this Mac yet · \(onCommand) gets it (\(megabytes(JudgeModelPins.totalBytes)))"
            }
            let about = "Auto is off: rv's rules decide alone. With auto on, rv's on-device model also checks"
                + " what the rules let through, and stops risky ones."
            var screen = Screen([.header("auto", pill: .off), .gap])
            screen.blocks += TryScreen.wrap(about, indent: "", width: width - 2).map { .text($0) }
            screen.blocks += [.gap, .rows([Screen.Row("Model", model, tone: .detail)]), .gap, .next("Turn it on", command: onCommand)]
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        case .watching:
            if json { return document(StatusDocument(state: .watching)) }
            let screen = Screen([
                .header("auto", pill: .watching), .gap,
                .text("Auto is watching only. It scores and logs; it stops nothing."), .gap,
                .rows([Screen.Row("Set by", "judge.mode \"shadow\" in config.json", tone: .detail)]), .gap,
                .next("Let it stop risky commands", command: onCommand),
            ])
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        case .on:
            let activity = activity(home: world.home, since: config.judgeSince, now: now, timeZone: world.timeZone)
            if json {
                return document(StatusDocument(
                    state: .on, since: config.judgeSince.map(ClockText.iso),
                    checked: activity.checked, stopped: activity.stops.count))
            }
            let when = config.judgeSince.map {
                "since \(ObserveRun.day($0, now: now, timeZone: world.timeZone))\(ClockText.hourMinute($0, timeZone: world.timeZone))"
            }
            let right = ([when].compactMap { $0 } + ["\(activity.checked) checked", "\(activity.stops.count) stopped"])
                .joined(separator: " · ")
            var screen = Screen([.header("auto", pill: .on, right: right), .gap])
            for record in activity.stops.suffix(shownStops).reversed() {
                screen.blocks.append(.raw("  " + row(record, ink: ink, timeZone: world.timeZone)))
            }
            if activity.stops.count > shownStops {
                screen.blocks.append(.raw("  " + ink.detail("\(activity.stops.count - shownStops) more:") + " " + ink.command("rv log")))
            } else if activity.stops.isEmpty == false {
                screen.blocks.append(.raw("  " + ink.detail("Why each one:") + " " + ink.command("rv log")))
            } else {
                screen.blocks.append(.text("Nothing stopped yet. rv's model checks what the rules let through."))
            }
            if world.observing {
                screen.blocks += [.gap, .rows([Screen.Row(
                    "Observing", "nothing stops while rv observes; auto's stops log as would-stops", tone: .detail, mark: .watching)])]
            }
            screen.blocks += [.gap, .next("Turn it off", command: offCommand, owner: true)]
            return SetupOutcome(stdout: screen.render(ink, width: width), exitCode: 0)
        }
    }

    // MARK: On

    /// `rv auto on`: the model (fetched when missing), the switch, then one
    /// harmless command through rvd to prove the judge answers. If it does
    /// not, the switch goes back and auto stays off. Returns the exit code.
    static func on(
        _ world: World, steps: inout InkSteps, json: Bool, write: (SetupOutcome) -> Void = CeremonyCLI.write
    ) async -> Int32 {
        let ink = steps.ink
        func emit(_ outcome: SetupOutcome, exit: Int32? = nil) -> Int32 {
            write(outcome)
            return exit ?? outcome.exitCode
        }
        guard world.supported else {
            if json { return emit(document(StatusDocument(state: .off, supported: false)), exit: EX_USAGE) }
            steps.line(unsupported(ink).trimmingCharacters(in: .newlines))
            return EX_USAGE
        }
        let store = world.store
        guard let config = store.readGuardConfig() else {
            return emit(failure(ConfigUnreadableRefusal.message(prefix: "rv auto failed"), ConfigUnreadableRefusal.exitCode))
        }
        if state(config) == .on {
            return emit(status(world, ink: ink, json: json))
        }
        // The model, as rvd will look for it once the judge is on.
        let started = world.now()
        switch world.health(liveConfig(config)) {
        case .ok(_, let bundle):
            steps.finish { _ in
                .done("Model found", detail: "\(JudgeModelPins.displayName) · \(megabytes(directoryBytes(bundle)))"
                    + (Ink.worthTiming(world.now().timeIntervalSince(started)).map { " " + $0 } ?? ""))
            }
        case .missing(.ft, _), .invalid(.ft, _, _):
            guard await fetch(world, steps: &steps, json: json) else {
                if json { return emit(document(StatusDocument(state: .off)), exit: EX_UNAVAILABLE) }
                steps.detail("Auto stays off. rv's rules still guard.")
                return EX_UNAVAILABLE
            }
        case .missing, .invalid, .off:
            if json { return emit(document(StatusDocument(state: .off)), exit: EX_UNAVAILABLE) }
            steps.finish { _ in .stopped("The model isn't on this Mac") }
            steps.detail("Auto stays off. rv's rules still guard. Get it by installing rv again.")
            return EX_UNAVAILABLE
        }
        // The switch, then the proof.
        let snapshot = store.autoSnapshot()
        do {
            try ConfigChangeAudit.$authorization.withValue(nil) { try store.setAuto(since: world.now()) }
        } catch let error as ObserveConfigWriteError {
            return emit(writeFailure(error))
        } catch {
            return emit(writeFailure(.unwritable))
        }
        let probeStart = ContinuousClock.now
        if json == false { steps.begin("Asking the judge") }
        let reading = await AutoProbe.run(ask: world.ask, budget: world.probeBudget)
        let waited = seconds(ContinuousClock.now - probeStart)
        guard case .answered(let stopped) = reading else {
            try? ConfigChangeAudit.$authorization.withValue(nil) { try store.restoreAuto(snapshot) }
            if json { return emit(document(StatusDocument(state: state(config))), exit: EX_UNAVAILABLE) }
            let why: String = switch reading {
            case .rvdDown: "rvd didn't answer"
            case .judgeNotAnswering(let reason): judgeWhy(reason)
            case .answered: ""
            }
            steps.finish { _ in .stopped("Judge didn't answer  \(ink.detail(why))\(ink.timingIfWorthIt(waited).map { " " + $0 } ?? "")") }
            steps.detail("Auto stays off. rv's rules still guard.")
            steps.line(ink.hint("Find and fix it:", command: "rv doctor"))
            return EX_UNAVAILABLE
        }
        if json {
            return emit(document(StatusDocument(state: .on, since: ClockText.iso(world.now()), checked: 0, stopped: 0)))
        }
        steps.finish { _ in .done("Judge ready", detail: "dev.rv.judge answered" + (Ink.worthTiming(waited).map { " " + $0 } ?? "")) }
        if stopped {
            steps.finish { _ in .watched("Checked a command  \(ink.detail("\(AutoProbe.command) · stopped, a false stop"))") }
        } else {
            steps.finish { _ in .done("Checked a command", detail: "\(AutoProbe.command) · allowed") }
        }
        steps.line()
        steps.verdict("\(ink.done) \(ink.name("Auto is on.")) rv's model checks what the rules let through.")
        steps.line("  Stops     \(ink.detail("risky ones, with the usual stop card"))")
        steps.line("  See       \(ink.command("rv auto"))  \(ink.detail("what it stopped today"))")
        if world.observing {
            steps.line("  Observing \(ink.detail("nothing stops while rv observes; auto's stops log as would-stops"))")
        }
        steps.line()
        steps.line(next(ink, "Turn it off", offCommand, owner: true))
        return 0
    }

    /// Fetches the pinned model behind a two-line progress bar. True when it
    /// is installed and checked.
    private static func fetch(_ world: World, steps: inout InkSteps, json: Bool) async -> Bool {
        let ink = steps.ink
        var bar = AutoProgress(ink: ink, animate: steps.animate && json == false, total: JudgeModelPins.totalBytes)
        let started = ContinuousClock.now
        let outcome = await world.fetch.run { bar.update($0) }
        bar.clear()
        let took = Ink.worthTiming(seconds(ContinuousClock.now - started)).map { " " + $0 } ?? ""
        if json { return outcome == .installed(bytes: JudgeModelPins.totalBytes) }
        switch outcome {
        case .installed:
            steps.finish { _ in
                .done("Model checked", detail: "\(JudgeModelPins.displayName) · \(JudgeModelPins.files.count) files, hashes match\(took)")
            }
            return true
        case .downloadFailed(let path):
            steps.finish { _ in .stopped("Couldn't get the model  \(ink.detail("\(path) didn't download"))") }
        case .verificationFailed(let path):
            steps.finish { _ in .stopped("The model didn't check out  \(ink.detail("\(path) isn't the pinned file"))") }
        case .installFailed:
            steps.finish { _ in .stopped("Couldn't put the model in place  \(ink.detail("~/.config/rv/models"))") }
        }
        return false
    }

    // MARK: Off

    /// `rv auto off`: the owner at a terminal, Touch ID or the password.
    /// Off when it is already off needs nothing.
    static func off(
        _ world: World, requester: HostModeRequester, ink: Ink, json: Bool,
        authenticate: (String) async throws -> String
    ) async -> SetupOutcome {
        let store = world.store
        guard let config = store.readGuardConfig() else {
            return failure(ConfigUnreadableRefusal.message(prefix: "rv auto failed"), ConfigUnreadableRefusal.exitCode)
        }
        guard state(config) != .off else {
            if json { return document(StatusDocument(state: .off, supported: world.supported)) }
            return SetupOutcome(stdout: "\(ink.mark(.off)) \(ink.name("Auto is off.")) rv's rules decide alone.\n", exitCode: 0)
        }
        guard requester.atTerminal else {
            return failure(notAtTerminal(requester, ink: ink), EX_NOPERM)
        }
        let authorization: String
        do {
            authorization = try await authenticate("turn auto off")
        } catch {
            return failure("rv auto off failed: device-owner authentication required; auto is still on\n", EX_NOPERM)
        }
        let now = world.now()
        let activity = activity(home: world.home, since: config.judgeSince, now: now, timeZone: world.timeZone)
        do {
            try ConfigChangeAudit.$authorization.withValue(authorization) { try store.setAuto(since: nil) }
        } catch let error as ObserveConfigWriteError {
            return writeFailure(error)
        } catch {
            return writeFailure(.unwritable)
        }
        if json {
            return document(StatusDocument(state: .off, checked: activity.checked, stopped: activity.stops.count))
        }
        var lines = ["\(ink.done) \(ink.name("Auto is off.")) rv's rules decide alone."]
        if state(config) == .on {
            var parts = ["\(activity.checked) checked", "\(activity.stops.count) stopped"]
            if let since = config.judgeSince { parts.append(duration(now.timeIntervalSince(since))) }
            lines.append("  While on  " + ink.detail(parts.joined(separator: " · ")))
        }
        lines += ["", next(ink, "Turn it on", onCommand)]
        return SetupOutcome(stdout: lines.joined(separator: "\n") + "\n", exitCode: 0)
    }

    /// Why rv won't ask for Touch ID here (`ObserveRun.notAtTerminal`'s words).
    static func notAtTerminal(_ requester: HostModeRequester, ink: Ink) -> String {
        guard requester.hasTerminal else {
            return "\(ink.stopped) rv auto off needs a terminal to ask for Touch ID or your password, and this has none.\n"
                + "\n  " + ink.detail("Run it yourself in a Terminal window:") + "\n    " + ink.command(offCommand) + "\n"
        }
        let names = requester.markerNames.map { DisplayedText.field($0) }
        let shown = names.isEmpty ? "an agent's variable" : names.joined(separator: ", ")
        let hosts = requester.callingHosts.map(\.agentName).sorted().joined(separator: ", ")
        return "\(ink.stopped) rv auto off won't ask for Touch ID here: \(shown)\n"
            + "  shows this shell was started by \(hosts.isEmpty ? "an agent" : hosts).\n"
            + "\n  " + ink.detail("Open a new Terminal window yourself and run:") + "\n    " + ink.command(offCommand) + "\n"
    }

    // MARK: Activity

    struct Activity: Equatable {
        /// Commands the judge scored since `since`.
        var checked: Int
        /// Judge stops (or would-stops while observing), oldest first.
        var stops: [DecisionRecord]
    }

    static let judgeLogTailBytes = 8 * 1024 * 1024

    /// The judge log's scored rows and the decision log's judge stops since
    /// `since` (else since midnight).
    static func activity(home: HomeDirectory, since: Date?, now: Date, timeZone: TimeZone) -> Activity {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let from = since ?? calendar.startOfDay(for: now)
        let configDirectory = RVPolicyPaths.configDirectory(home: home)
        let judgeLog = configDirectory.appendingPathComponent("judge-log.jsonl", isDirectory: false)
        var tail = Data()
        if case .success(let data?) = OwnerOnlyFile.readTail(judgeLog, maximumBytes: judgeLogTailBytes) { tail = data }
        let checked = JudgeNote.parseAll(tail).filter { $0.time >= from && $0.action != nil }.count
        let records = LogRun.decisionLog(configDirectory: configDirectory, now: now)?.records ?? []
        let stops = records.filter { $0.time >= from && isJudgeStop($0) }
        return Activity(checked: checked, stops: stops)
    }

    static func isJudgeStop(_ record: DecisionRecord) -> Bool {
        guard let rule = record.wouldBe?.rule ?? record.rule, let id = RuleID(rawValue: rule) else { return false }
        return JudgeRule(id) != nil
    }

    /// `21:52  claude  curl -s $URL | python3 -   ✕`.
    static func row(_ record: DecisionRecord, ink: Ink, timeZone: TimeZone) -> String {
        let what = record.command ?? record.path ?? ""
        let shown = DisplayedText.field(what.count > 40 ? String(what.prefix(39)) + "…" : what)
        let host: String = switch record.host {
        case .tty: "you"
        case .hook(let hook): hook.rawValue
        }
        let padded = shown.padding(toLength: max(shown.count, 40), withPad: " ", startingAt: 0)
        let glyph = record.wouldBe == nil ? ink.stopped : ink.watched
        return "\(ClockText.hourMinute(record.time, timeZone: timeZone))  \(host.padding(toLength: 6, withPad: " ", startingAt: 0))  \(padded) \(glyph)"
    }

    // MARK: Words

    static func liveConfig(_ config: GuardConfig) -> GuardConfig {
        var live = config
        live.judgeMode = .live
        return live
    }

    static func unsupported(_ ink: Ink) -> String {
        "\(ink.mark(.off)) Auto isn't on this system yet: rv's model runs on macOS only. rv's rules still guard everything.\n"
    }

    /// `> Turn it on: rv auto on`, with the owner's tail when only the
    /// owner can type it.
    static func next(_ ink: Ink, _ words: String, _ command: String, owner: Bool = false) -> String {
        ink.hint(words + ":", command: command) + (owner ? ink.detail(Screen.ownerTail) : "")
    }

    /// The judge's own failure reason, in a few words.
    static func judgeWhy(_ reason: String) -> String {
        if reason.contains("still loading") { return "the model is still loading" }
        if reason.contains("not reachable") { return "dev.rv.judge not running" }
        if reason.contains("queue is full") { return "the judge is busy" }
        return "the judge failed to answer"
    }

    /// `649 MB`.
    static func megabytes(_ bytes: Int64) -> String {
        "\(Int((Double(bytes) / 1_000_000).rounded())) MB"
    }

    /// `2h 05m`, `14m`, `40s`.
    static func duration(_ interval: TimeInterval) -> String {
        let whole = max(0, Int(interval))
        if whole < 60 { return "\(whole)s" }
        let minutes = whole / 60
        if minutes < 60 { return "\(minutes)m" }
        let rest = minutes % 60
        return "\(minutes / 60)h \(rest < 10 ? "0" : "")\(rest)m"
    }

    static func directoryBytes(_ url: URL) -> Int64 {
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let file as URL in walker {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    static func seconds(_ duration: Duration) -> Double {
        let (whole, atto) = duration.components
        return Double(whole) + Double(atto) / 1e18
    }

    private static func document(_ status: StatusDocument) -> SetupOutcome {
        SetupOutcome(stdout: ((try? RobotJSON.encode(status)) ?? "") + "\n", exitCode: 0)
    }

    private static func failure(_ stderr: String, _ exitCode: Int32) -> SetupOutcome {
        SetupOutcome(stdout: "", stderr: stderr, exitCode: exitCode)
    }

    private static func writeFailure(_ error: ObserveConfigWriteError) -> SetupOutcome {
        switch error {
        case .unreadable:
            failure(ConfigUnreadableRefusal.message(prefix: "rv auto failed"), ConfigUnreadableRefusal.exitCode)
        case .unrecorded(let unrecorded):
            failure(ConfigChangeRefusal.message(command: "auto", unrecorded), ConfigChangeRefusal.exitCode)
        case .unwritable:
            failure(CLIErrorLine.text("rv could not write config.json, so auto did not change"), EX_CANTCREAT)
        }
    }
}
