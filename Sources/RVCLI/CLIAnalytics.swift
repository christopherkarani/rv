import ArgumentParser
import Foundation
import RVAnalytics
import RVDomain
import RVPolicy

/// Which rv commands run, by name: what people use and where they get lost.
/// `rv`'s entry point records each run before it exits; the count lands in
/// `analytics-commands.json` and rides the next `daily_active`
/// (`AnalyticsCommandCounts`). Only the command's name and how it ended:
/// never its arguments.
public enum CommandCounting {
    /// Records one run of `arguments` (after aliases are expanded) that
    /// ended with `exitCode`. Nothing when analytics is off, when this
    /// build carries no key (open trees, so nothing is written for no one
    /// to read) or there is no home. `rv hook` (an agent's every tool
    /// call) is not counted.
    public static func record(arguments: [String], exitCode: Int32, environment: [String: String]) {
        guard AnalyticsCredentials.apiKey(environment: environment).isEmpty == false,
              let paths = AnalyticsPaths.makeFromEnvironment(environment: environment),
              let key = key(arguments: arguments, exitCode: exitCode, environment: environment)
        else { return }
        AnalyticsCommandCounts.record(
            key, paths: paths, preferences: AnalyticsPreferences.load(from: paths, environment: environment))
    }

    /// `status`, `keys_list`, `unknown_failed`, `agent_log`: the command's
    /// name (and its subcommand's, when it has one), `_failed` or `_usage`
    /// or `_cancelled` when it did not end well, `agent_` or `ci_` in front
    /// when an agent or CI ran it. Nil for `rv hook`.
    static func key(arguments: [String], exitCode: Int32, environment: [String: String]) -> String? {
        guard let name = name(arguments) else { return nil }
        var key = name
        switch exitCode {
        case 0: break
        case ExitStatus.usage.rawValue: key += "_usage"
        case 130: key += "_cancelled"
        default: key += "_failed"
        }
        if AgentHostMarkers.underAnAgent(in: environment) {
            key = "agent_" + key
        } else if let ci = environment["CI"], ci.isEmpty == false, ci != "0", ci.lowercased() != "false" {
            key = "ci_" + key
        }
        return key
    }

    /// The command's name from rv's own command list; `unknown` for a word
    /// rv does not know. Never a word the person typed that rv does not own.
    static func name(_ arguments: [String]) -> String? {
        guard let first = arguments.first else { return "rv" }
        switch first {
        case "-h", "--help", "help": return "help"
        case "--version", "-v", "version": return "version"
        case "hook": return nil
        default: break
        }
        if first.hasPrefix("-") { return "flag" }
        guard let command = RV.configuration.subcommands.first(where: { $0._commandName == first }) else {
            return "unknown"
        }
        let children = command.configuration.subcommands
        if arguments.count > 1,
           let child = children.first(where: { $0._commandName == arguments[1] })
        {
            return first + "_" + child._commandName
        }
        return first
    }
}

/// `box_start`: did `rv claude|codex|agy|opencode|pi` reach Ready, how
/// long it took, and what stopped it when it did not. One start per `rv`
/// process, so the state is the process's.
enum BoxStartAnalytics {
    private struct State: Sendable {
        var agent: String?
        var sent = false
    }

    private static let state = Locked(State())

    /// The front door for `agent` began.
    static func began(agent: String) {
        state.withLock { $0 = State(agent: agent) }
    }

    /// The agent drew its first screen: the start worked. Sent in the
    /// background; the session goes on for minutes or hours.
    static func ready(wall: BoxWall, seconds: Double) {
        guard let agent = claim() else { return }
        send(.boxStart(agent: agent, result: .ready, wall: wall.rawValue, seconds: Int(seconds.rounded()), failure: nil),
             wait: false)
    }

    /// The front door ended before Ready: `failure` is a fixed code
    /// (`BoxStartFailure.code`). Waits a moment for the send, then rv exits.
    static func ended(failure: String, cancelled: Bool) {
        guard let agent = claim() else { return }
        send(.boxStart(agent: agent, result: cancelled ? .cancelled : .failed, wall: nil, seconds: nil, failure: failure),
             wait: true)
    }

    /// The agent, once: false after `ready` or `ended` already sent.
    private static func claim() -> String? {
        state.withLock { state in
            guard state.sent == false, let agent = state.agent else { return nil }
            state.sent = true
            return agent
        }
    }

    private static func send(_ event: AnalyticsEvent, wait: Bool) {
        var environment = CLIProcess.environment()
        if let home = CLIProcess.home() { environment["HOME"] = home.rawValue }
        // No key in this build: send nothing and make no analytics id.
        guard AnalyticsCredentials.apiKey(environment: environment).isEmpty == false,
              let coordinator = AnalyticsBootstrap.makeLive(productVersion: ProductVersion.semver, environment: environment)
        else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await coordinator.capture(event)
            done.signal()
        }
        if wait { _ = done.wait(timeout: .now() + 2) }
    }
}
