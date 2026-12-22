import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// `rv hooks claude`: everything rv does for one agent, on one screen.
enum HooksPage {
    /// One change to this agent's setting, from the audit trail.
    struct Change: Equatable {
        var at: Date
        var to: String
        /// The owner's check passed for it.
        var owner: Bool
    }

    struct Extras: Equatable {
        var settingsPath = ""
        var stops: [String] = []
        var rules = 0
        var mcpThroughRV: [String] = []
        var mcpDirect: [String] = []
        var keys: [String] = []
        var changes: [Change] = []
    }

    static let shownChanges = 3

    static func screen(
        _ agent: HooksFacts.Agent, _ facts: HooksFacts, _ extras: Extras, now: Date, timeZone: TimeZone = .current
    ) -> Screen {
        let state = facts.state(agent)
        let host = agent.host.rawValue
        let pill: Verdict? = switch state {
        case .on: .on
        case .watching: .watching
        case .off: .off
        default: nil
        }
        var blocks: [Screen.Block] = [.header(agent.host.agentName, pill: pill, state: state == .needsYou ? .watching : .stopped), .gap]
        var rows = [hook(agent, state, facts, extras, now: now, timeZone: timeZone)]
        rows += setting(agent, state, facts, timeZone: timeZone)
        if extras.stops.isEmpty == false {
            var spans = [Screen.Span(list(extras.stops, shown: 5))]
            if extras.rules > 0 { spans.append(Screen.Span(extras.rules == 1 ? " · 1 rule of yours" : " · \(extras.rules) rules of yours")) }
            spans.append(Screen.Span("  same for every agent", .detail))
            rows.append(Screen.Row("Stops", spans))
        }
        let tally = Array(HooksBoard.tallySpans(agent.today).dropFirst())
        rows.append(Screen.Row("Today", tally.isEmpty ? [Screen.Span("no calls yet", .detail)] : tally))
        if extras.mcpThroughRV.isEmpty == false || extras.mcpDirect.isEmpty == false {
            var spans: [Screen.Span] = []
            if extras.mcpThroughRV.isEmpty == false {
                spans = [Screen.Span(list(extras.mcpThroughRV, shown: 4)), Screen.Span(" through rv", .detail)]
            }
            if extras.mcpDirect.isEmpty == false {
                spans.append(Screen.Span((spans.isEmpty ? "" : " · ") + "\(extras.mcpDirect.count) not through rv", .warn))
            }
            rows.append(Screen.Row("MCP", spans))
        }
        if extras.keys.isEmpty == false {
            rows.append(Screen.Row("Keys", [Screen.Span(list(extras.keys, shown: 4)), Screen.Span(" · stand-ins only", .detail)]))
        }
        if let running = facts.boxes[agent.host.rawValue], running > 0 {
            rows.append(Screen.Row("Boxes", running == 1 ? "1 running" : "\(running) running"))
        }
        blocks.append(.rows(rows))
        if extras.changes.isEmpty == false {
            blocks += [.gap, .note("Recent changes")]
            blocks += extras.changes.sorted { $0.at > $1.at }.prefix(shownChanges).map {
                .text("\(ObserveRun.day($0.at, now: now, timeZone: timeZone))\(ClockText.hourMinute($0.at, timeZone: timeZone))  \(change($0))")
            }
        }
        blocks += [.gap, next(state, host: host, facts: facts)]
        return Screen(blocks)
    }

    private static func hook(
        _ agent: HooksFacts.Agent, _ state: HookState, _ facts: HooksFacts, _ extras: Extras, now: Date, timeZone: TimeZone
    ) -> Screen.Row {
        let path = Screen.Span("  " + DisplayedText.field(extras.settingsPath), .detail)
        guard state.needsAHand == false else {
            return Screen.Row("Hook", [Screen.Span(HooksBoard.stateWord(state), state == .needsYou || state == .taken ? .warn : .bad),
                                       Screen.Span("  " + HooksBoard.reason(agent, state), .detail)])
        }
        switch state {
        case .off, .notHere:
            return Screen.Row("Hook", HooksBoard.stateWord(state), tone: .detail)
        default:
            if let proof = agent.proof, proof.stopped {
                return Screen.Row("Hook", [Screen.Span("✓", .good), Screen.Span(" proved \(HooksBoard.ago(proof.at, now: now))"), path])
            }
            if let last = agent.lastCall {
                return Screen.Row("Hook", [Screen.Span("in place · last call \(HooksBoard.ago(last, now: now))"), path])
            }
            return Screen.Row("Hook", [Screen.Span("in place · not proved yet"), path])
        }
    }

    /// Only when something other than the pill needs saying.
    private static func setting(
        _ agent: HooksFacts.Agent, _ state: HookState, _ facts: HooksFacts, timeZone: TimeZone
    ) -> [Screen.Row] {
        if facts.teamPin { return [Screen.Row("Set by", "your team, so it can't be turned down")] }
        if state == .watching, facts.observesAll { return [Screen.Row("Set by", "every agent is watching")] }
        if let ends = facts.watchEnds(agent) {
            return [Screen.Row("Until", ClockText.hourMinute(ends, timeZone: timeZone) + ", then it stops again")]
        }
        if let block = agent.agentBlock, agent.mode != .block {
            return [Screen.Row("Until", "\(ClockText.hourMinute(block.until, timeZone: timeZone)), set by an agent")]
        }
        return []
    }

    private static func next(_ state: HookState, host: String, facts: HooksFacts) -> Screen.Block {
        let command = HooksBoard.command
        switch state {
        case .gone, .broken: return .next("Put the hook back", command: "\(command) fix")
        case .unproved: return .next("Find out why", command: CommandVocabulary.Command.doctor.invocation)
        case .watching where facts.observesAll || facts.pause != nil: return .next("Stop again", command: "\(command) all on")
        case .watching: return .next("Stop again", command: "\(command) \(host) on")
        case .off: return .next("Put rv back in it", command: "\(command) \(host) on")
        default: return .next("What it ran", command: "\(CommandVocabulary.Command.log.invocation) --host \(host)")
        }
    }

    static func list(_ names: [String], shown: Int) -> String {
        let safe = names.prefix(shown).map { DisplayedText.field($0) }.joined(separator: " · ")
        return names.count > shown ? safe + " · \(names.count - shown) more" : safe
    }

    static func change(_ change: Change) -> String {
        let what: String = switch change.to {
        case "block": "set on"
        case "observe": "set to watch"
        case "off": "turned off"
        case ConfigChangeWord.unset: "timed setting ended"
        case let text where text.hasPrefix("watching until"): "set to watch for a while"
        case let text where text.hasPrefix("block until"): "set on for an hour by an agent"
        default: "changed"
        }
        return change.owner ? what + ", you confirmed it" : what
    }
}

private enum ConfigChangeWord {
    static let unset = "unset"
}
