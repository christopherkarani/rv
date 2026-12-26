#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import RVDomain
import RVHistory
import RVPolicy
import RVPresentation
import RVTheme

/// `rv hooks <agent> on|watch|off`, `rv hooks all on|watch` and the timed
/// watch. Turning stops down needs the owner at a terminal; turning them
/// up needs nobody (Chris, 2026-12-21). `HostModeRun`, `ObserveRun` and
/// `PauseRun` do the writing; this says it in one look.
enum HooksChange {
    typealias OwnerCheck = (String) async throws -> OwnerApproval

    static func set(
        _ setting: HookSetting, for host: HookHost, lasting seconds: TimeInterval? = nil,
        env: SetupEnvironment, requester: HostModeRequester, json: Bool = false,
        ink: Ink = Ink(colorOffPalette), width: Int = 80,
        now: () -> Date = Date.init, timeZone: TimeZone = .current,
        authenticate: OwnerCheck
    ) async -> SetupOutcome {
        let name = host.agentName
        let typed = "\(HooksBoard.command) \(host.rawValue) \(setting.rawValue)" + (seconds.map { " \(Int($0 / 60))m" } ?? "")
        if setting != .on {
            if env.managedEnforce(env.home) {
                return refuse("Your team keeps rv stopping for \(name)", exitCode: EX_NOPERM)
            }
            guard requester.atTerminal else { return onlyYou(typed) }
        }
        let store = HostModeStore(configDirectory: RVPolicyPaths.configDirectory(home: env.home))
        guard let config = store.readGuardConfig() else {
            return SetupOutcome(stdout: "", stderr: ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        }
        if let seconds {
            return await watch(
                host, lasting: seconds, config: config, store: store, env: env, json: json, ink: ink, width: width,
                now: now, timeZone: timeZone, authenticate: authenticate)
        }
        let outcome = await HostModeRun.setMode(
            setting.mode, for: host, env: env, json: false, requester: requester, now: now(), timeZone: timeZone,
            blockNeedsOwner: false,
            authenticate: { try await authenticate("\(setting == .off ? "take rv out of" : "let every command run in") \(name)") })
        // An agent's own block that ends by itself, and every refusal, keep
        // the words `rv host mode` gives them.
        guard outcome.exitCode == 0 else { return outcome }
        // Ending a timed watch early only tightens, as `rv pause --end` does.
        if config.timedWatches[host] != nil {
            do { try store.clearTimedWatch(for: host) } catch { return writeFailure(error) }
        }
        let temporary = store.readGuardConfig()?.temporaryBlock(for: host, at: now()) != nil
        guard setting != .on || requester.atTerminal || temporary == false else { return outcome }
        if json { return document(env, only: host, now: now()) }
        var blocks: [Screen.Block] = [.header(HooksBoard.word, state: setting == .on ? .on : setting == .off ? .off : .watching, right: name), .gap]
        switch setting {
        case .on:
            // `on` changes the setting; a lost or old hook still needs `fix`.
            let state = (try? HooksRead.facts(env, now: now())).flatMap { facts in facts.agent(host).map(facts.state) }
            if state == .notHere {
                blocks.append(.result(.done, "\(name) is on", detail: "rv guards it once it's on this machine"))
                break
            }
            if let state, [.gone, .broken, .taken].contains(state) {
                blocks += [.result(.watching, "\(name) is set to on, but rv's hook isn't in place"), .gap,
                           .next("Put the hook back", command: "\(HooksBoard.command) \(HooksRequest.fixWord)")]
                break
            }
            blocks.append(.result(.done, "\(name) is on", detail: "rv stops what your stop list stops"))
            if let step = SetupScreenWords.manualStep(host), config.hosts[host] == .off { blocks.append(.note(step)) }
            if ObserveRun.observing(env) || config.activePause(at: now()) != nil {
                blocks += [.note("Every agent is watching right now, so it only watches until you turn that off"), .gap,
                           .next("Stop again", command: "\(HooksBoard.command) all on")]
            }
        case .watch:
            blocks += [.result(.watching, "\(name) is watching", detail: "its commands run, and rv logs what it would stop"), .gap,
                       .next("Stop again", command: "\(HooksBoard.command) \(host.rawValue) on")]
        case .off:
            blocks += [.result(.off, "\(name) is off", detail: "rv took its hook out"), .gap,
                       .next("Put it back", command: "\(HooksBoard.command) \(host.rawValue) on")]
        }
        return SetupOutcome(stdout: Screen(blocks).render(ink, width: width), exitCode: 0)
    }

    private static func watch(
        _ host: HookHost, lasting seconds: TimeInterval, config: GuardConfig, store: HostModeStore,
        env: SetupEnvironment, json: Bool, ink: Ink, width: Int,
        now: () -> Date, timeZone: TimeZone, authenticate: OwnerCheck
    ) async -> SetupOutcome {
        let name = host.agentName
        do {
            try SetupRun.requireInstalledCopy(env)
        } catch {
            return refuse("Nothing changed: run the installed rv (\(env.rvPath)), not this copy", exitCode: EX_USAGE)
        }
        switch config.hosts[host] ?? (config.mode == .observe ? .observe : .block) {
        case .off:
            return refuse("\(name) is off, so there is nothing to watch", commands: ["\(HooksBoard.command) \(host.rawValue) on"], exitCode: EX_USAGE)
        case .observe:
            return refuse(
                "\(name) already watches until you turn it on", commands: ["\(HooksBoard.command) \(host.rawValue) on"], exitCode: EX_USAGE)
        case .block: break
        }
        let approval: OwnerApproval
        do {
            approval = try await authenticate("let every command run in \(name) for \(PauseRun.spoken(seconds))")
        } catch {
            return refuse("That needs Touch ID or your password, so \(name) is still on", exitCode: EX_NOPERM)
        }
        let start = now()
        let window = GuardWindow(startingAt: start, lasting: seconds)
        do {
            let authority = ChangeAuthority.owner(approval)
            try store.saveTimedWatch(for: host, window: window, by: authority)
            if let block = config.temporaryBlock(for: host, at: start) {
                try store.endTemporaryBlock(for: host, window: block, at: start, by: authority)
            }
        } catch {
            return writeFailure(error)
        }
        if json { return document(env, only: host, now: start) }
        let until = ClockText.hourMinute(window.until, timeZone: timeZone)
        return SetupOutcome(
            stdout: Screen([
                .header(HooksBoard.word, state: .watching, right: name), .gap,
                .result(.watching, "\(name) is watching until \(until)", detail: "then it stops again by itself"),
                .note("Its commands run, and rv logs what it would have stopped"), .gap,
                .next("Stop again now", command: "\(HooksBoard.command) \(host.rawValue) on"),
            ]).render(ink, width: width),
            exitCode: 0)
    }

    /// `rv hooks all watch [30m]` is `rv observe on` or `rv pause 30m`;
    /// `rv hooks all on` ends both. What one agent is set to stays.
    static func all(
        _ setting: HookSetting, lasting seconds: TimeInterval? = nil,
        env: SetupEnvironment, requester: HostModeRequester, json: Bool = false,
        ink: Ink = Ink(colorOffPalette), width: Int = 80,
        now: () -> Date = Date.init, timeZone: TimeZone = .current,
        authenticate: OwnerCheck
    ) async -> SetupOutcome {
        var blocks: [Screen.Block]
        switch setting {
        case .off:
            return refuse(
                "Turn agents off one at a time, or take rv off this machine",
                commands: ["\(HooksBoard.command) claude off", CommandVocabulary.Command.uninstall.invocation], exitCode: EX_USAGE)
        case .on:
            for outcome in [ObserveRun.off(env, now: now()), PauseRun.end(env, now: now())] where outcome.exitCode != 0 {
                return outcome
            }
            guard json == false else { return document(env, now: now()) }
            blocks = [.header(HooksBoard.word, pill: .on), .gap, .result(.done, "rv is stopping again")]
            if let facts = try? HooksRead.facts(env, now: now()) {
                let left = facts.here.filter { [.watching, .off].contains(facts.state($0)) }
                blocks += HooksBoard.ordered(facts).filter(left.contains).map {
                    .note("\($0.host.agentName) stays \(HooksBoard.stateWord(facts.state($0))): \(HooksBoard.command) \($0.host.rawValue) on")
                }
            }
        case .watch:
            let typed = "\(HooksBoard.command) all watch" + (seconds.map { " \(Int($0 / 60))m" } ?? "")
            guard requester.atTerminal else { return onlyYou(typed) }
            let outcome = if let seconds {
                await PauseRun.pause(for: seconds, env: env, requester: requester, now: now, timeZone: timeZone, authenticate: authenticate)
            } else {
                await ObserveRun.on(env: env, requester: requester, now: now, timeZone: timeZone, authenticate: authenticate)
            }
            guard outcome.exitCode == 0 else { return outcome }
            guard json == false else { return document(env, now: now()) }
            blocks = [.header(HooksBoard.word, pill: .watching), .gap]
            if seconds != nil, let pause = GuardConfig.read(home: env.home).activePause(at: now()) {
                blocks += [
                    .result(.watching, "Every agent is watching until \(ClockText.hourMinute(pause.until, timeZone: timeZone))",
                            detail: "then rv stops again by itself"),
                    .note("Still stopped: rm -rf ~ and /, secret files, rv's own files"),
                ]
            } else {
                blocks += [
                    .result(.watching, "Every agent is watching", detail: "nothing stops until you turn it back on"),
                    .note("rv's own files and secret files run too, and rv logs what it would have stopped"),
                ]
            }
            blocks += [.gap, .next("Stop again", command: "\(HooksBoard.command) all on")]
        }
        return SetupOutcome(stdout: Screen(blocks).render(ink, width: width), exitCode: 0)
    }

    static func onlyYou(_ typed: String) -> SetupOutcome {
        SetupOutcome(
            stdout: "",
            stderr: CLIErrorLine.text(
                "Only you can turn rv down, at your own terminal", label: "Ask your person to run", commands: [typed],
                detail: ["An agent can make rv stricter, never looser"]),
            exitCode: EX_NOPERM)
    }

    static func refuse(_ what: String, commands: [String] = [], exitCode: Int32) -> SetupOutcome {
        SetupOutcome(stdout: "", stderr: CLIErrorLine.text(what, commands: commands), exitCode: exitCode)
    }

    static func document(_ env: SetupEnvironment, only: HookHost? = nil, now: Date, boxes: [String: Int] = [:]) -> SetupOutcome {
        do {
            let facts = try HooksRead.facts(env, now: now, boxes: boxes)
            return SetupOutcome(stdout: try RobotJSON.encode(HooksBoard.document(facts, only: only)) + "\n", exitCode: 0)
        } catch {
            return refuse("rv couldn't read the agents' hooks", commands: [CommandVocabulary.Command.doctor.invocation], exitCode: EX_SOFTWARE)
        }
    }

    private static func writeFailure(_ error: Error) -> SetupOutcome {
        switch error {
        case let TimedWatchWriteError.file(cause): writeFailure(cause)
        case let TimedWatchWriteError.unrecorded(cause): writeFailure(cause)
        case OwnerConfigWriteError.unreadable:
            SetupOutcome(stdout: "", stderr: ConfigUnreadableRefusal.message, exitCode: ConfigUnreadableRefusal.exitCode)
        case let unrecorded as ConfigChangeUnrecorded:
            SetupOutcome(
                stdout: "", stderr: ConfigChangeRefusal.message(command: HooksBoard.word, unrecorded),
                exitCode: ConfigChangeRefusal.exitCode(unrecorded.reason))
        default:
            refuse("rv couldn't write config.json, so nothing changed", exitCode: EX_CANTCREAT)
        }
    }
}
