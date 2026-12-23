import Foundation
import RVDomain
import RVPresentation
import RVTheme

/// What `rv hooks` knows, read once (`HooksRead`). The board, the agent
/// page and `--json` are pure functions of it.
struct HooksFacts: Equatable {
    struct Agent: Equatable {
        var host: HookHost
        var wiring: DoctorHostState
        /// The mode stored for this agent (`rv host list`'s effective mode),
        /// before a timed watch, an agent's block or a machine-wide switch.
        var mode: HostMode
        /// The owner's `rv hooks <agent> watch 30m`, while open.
        var timedWatch: GuardWindow? = nil
        /// An agent's one-hour block, while open.
        var agentBlock: GuardWindow? = nil
        /// The last proof call through this agent's own hook, and whether
        /// it stopped.
        var proof: HookProofTimes.Entry? = nil
        /// The newest real call from this agent in the decision log.
        var lastCall: Date? = nil
        var today = Tally()
    }

    struct Tally: Equatable {
        var ran = 0
        var stopped = 0
        var wouldStop = 0
    }

    var agents: [Agent]
    /// `rv observe on` / `rv hooks all watch`.
    var observesAll = false
    /// `rv pause` / `rv hooks all watch 30m`.
    var pause: GuardWindow? = nil
    /// An organization gate keeps rv stopping for every agent.
    var teamPin = false
    /// Agents running in boxes now, by the box's own agent name.
    var boxes: [String: Int] = [:]
    /// config.json exists and rv can't read it.
    var configUnreadable = false

    func agent(_ host: HookHost) -> Agent? { agents.first { $0.host == host } }
}

/// The one state a row shows: the most urgent thing true of the agent.
enum HookState: String, Encodable, Equatable {
    case on
    case watching
    case off
    /// A step only the agent's own screen can do.
    case needsYou = "needs_you"
    /// rv set it up and the hook file is gone, or it never got one.
    case gone
    /// Written by an older rv, edited, or naming an rv that isn't there.
    case broken
    /// The hook is in place and its last proof call did not stop.
    case unproved
    /// Another tool's file sits where rv's hook goes.
    case taken
    case notHere = "not_here"

    /// `rv hooks fix` can repair it without a person.
    var isFixable: Bool { self == .gone || self == .broken }
    var needsAHand: Bool {
        switch self {
        case .needsYou, .gone, .broken, .unproved, .taken: true
        case .on, .watching, .off, .notHere: false
        }
    }
}

extension HooksFacts {
    func state(_ agent: Agent) -> HookState {
        if agent.wiring == .missing { return .notHere }
        if agent.mode == .off, teamPin == false { return .off }
        switch agent.wiring {
        case .missing: return .notHere
        case .absentFile: return .gone
        case .broken: return .broken
        case .occupied: return .taken
        case .wired: break
        }
        // A proof runs rv's hook line itself, so only a real call shows the
        // agent has accepted the hook.
        if SetupScreenWords.manualStep(agent.host) != nil, agent.lastCall == nil { return .needsYou }
        if agent.proof?.stopped == false { return .unproved }
        return watches(agent) ? .watching : .on
    }

    /// Whether rvd lets this agent's stops run now: the ladder in
    /// `GuardModeResolution`, with the organization pin first.
    func watches(_ agent: Agent) -> Bool {
        if teamPin { return false }
        if observesAll || pause != nil { return true }
        if agent.agentBlock != nil { return false }
        if agent.timedWatch != nil { return true }
        return agent.mode != .block
    }

    /// When watching ends by itself; nil when it doesn't.
    func watchEnds(_ agent: Agent) -> Date? {
        guard watches(agent), observesAll == false else { return nil }
        return pause?.until ?? agent.timedWatch?.until
    }

    var here: [Agent] { agents.filter { state($0) != .notHere } }
}

enum HooksBoard {
    static let word = CommandVocabulary.Command.hooks.rawValue
    static let command = CommandVocabulary.Command.hooks.invocation

    static func board(_ facts: HooksFacts, now: Date, timeZone: TimeZone = .current) -> Screen {
        let here = ordered(facts)
        guard here.isEmpty == false else {
            return Screen([
                .header(word), .gap,
                .empty("No agents on this machine yet.", command: nil),
                .note(SetupScreenWords.guardsWhenInstalled),
            ])
        }
        let states = here.map { facts.state($0) }
        let stopping = states.filter { $0 == .on }.count
        let pill: Verdict? = if facts.observesAll || facts.pause != nil, facts.teamPin == false { .watching }
            else if stopping > 0 { .on }
            else if states.contains(.watching) { .watching }
            else if states.allSatisfy({ $0 == .off }) { .off }
            else { nil }
        var blocks: [Screen.Block] = [
            .header(word, pill: pill, state: .stopped, note: "\(stopping) of \(here.count) stopping"), .gap,
        ]
        if facts.configUnreadable {
            blocks += [.card(.warn, ["rv can't read config.json, so every agent is stopping"]), .gap]
        }
        blocks.append(.rows(here.map { row($0, facts, now: now, timeZone: timeZone) }))
        var tail: [Screen.Block] = []
        if facts.boxes.isEmpty == false {
            tail.append(.note("In boxes  \(boxWords(facts.boxes))   the box guards these"))
        }
        let away = facts.agents.filter { facts.state($0) == .notHere }.map(\.host)
        if away.isEmpty == false {
            tail.append(.note("Not here  \(SetupScreenWords.names(away))"))
        }
        if facts.teamPin { tail.append(.note("Your team keeps rv stopping for every agent")) }
        if tail.isEmpty == false { blocks += [.gap] + tail }
        blocks += [.gap, next(facts, here)]
        return Screen(blocks)
    }

    /// Healthy agents by name, then the ones that need a hand.
    static func ordered(_ facts: HooksFacts) -> [HooksFacts.Agent] {
        let here = facts.here.sorted { $0.host.agentName.lowercased() < $1.host.agentName.lowercased() }
        return here.filter { facts.state($0).needsAHand == false } + here.filter { facts.state($0).needsAHand }
    }

    private static func next(_ facts: HooksFacts, _ here: [HooksFacts.Agent]) -> Screen.Block {
        if here.contains(where: { facts.state($0).isFixable }) {
            return .next("Put the hooks back", command: "\(command) fix")
        }
        if facts.observesAll || facts.pause != nil, facts.teamPin == false {
            return .next("Stop again", command: "\(command) all on")
        }
        return .next("Everything rv does for one", command: "\(command) \(here[0].host.rawValue)")
    }

    static func boxWords(_ boxes: [String: Int]) -> String {
        boxes.sorted { $0.key < $1.key }
            .map { DisplayedText.field($0.key) + ($0.value > 1 ? " ×\($0.value)" : "") }.joined(separator: " · ")
    }

    static func stateWord(_ state: HookState) -> String {
        switch state {
        case .on: "on"
        case .watching: "watching"
        case .off: "off"
        case .needsYou: "needs you"
        case .gone: "no hook"
        case .broken: "old hook"
        case .unproved: "not stopping"
        case .taken: "taken"
        case .notHere: "not here"
        }
    }

    static func row(_ agent: HooksFacts.Agent, _ facts: HooksFacts, now: Date, timeZone: TimeZone) -> Screen.Row {
        let state = facts.state(agent)
        let word = pad(stateWord(state), 14)
        let mark: Mark
        let bar: Tone?
        switch state {
        case .on: (mark, bar) = (.live, nil)
        case .watching: (mark, bar) = (.watching, nil)
        case .off, .notHere: (mark, bar) = (.off, nil)
        case .needsYou, .taken: (mark, bar) = (.watching, .warn)
        case .gone, .broken, .unproved: (mark, bar) = (.stopped, .bad)
        }
        var spans: [Screen.Span] = [Screen.Span(word)]
        if state.needsAHand || state == .off {
            spans.append(Screen.Span(reason(agent, state), .detail))
        } else {
            let tally = tallySpans(agent.today)
            let when = freshness(agent, facts, now: now, timeZone: timeZone)
            spans.append(Screen.Span(tally.isEmpty ? when : pad(when, 18), .detail))
            spans += tally
        }
        return Screen.Row(agent.host.agentName, spans, mark: mark, bar: bar)
    }

    /// Why a row needs a hand, and what to do when it is not `rv hooks fix`.
    static func reason(_ agent: HooksFacts.Agent, _ state: HookState) -> String {
        switch state {
        case .needsYou: step(agent.host) ?? ""
        case .gone: "rv's hook isn't in its settings"
        case .broken: "from an older rv, or changed"
        case .unproved: "the last test stop failed · rv doctor"
        case .taken: HostAdapterInstallation.wholeProgramHosts.contains(agent.host)
            ? "another tool's file is where rv's hook goes" : "rv can't add to its settings file as it is"
        case .off: "rv isn't in this agent"
        case .on, .watching, .notHere: ""
        }
    }

    /// `No calls yet: in Codex, type /hooks and trust rv`.
    static func step(_ host: HookHost) -> String? {
        guard let line = SetupScreenWords.manualStep(host), let colon = line.range(of: ": ") else { return nil }
        return "no calls yet: " + line[colon.upperBound...]
    }

    /// Until when it watches, else the proof, else the last real call.
    static func freshness(_ agent: HooksFacts.Agent, _ facts: HooksFacts, now: Date, timeZone: TimeZone) -> String {
        if let ends = facts.watchEnds(agent) { return "until \(ClockText.hourMinute(ends, timeZone: timeZone))" }
        if facts.watches(agent) == false, let block = agent.agentBlock {
            return "until \(ClockText.hourMinute(block.until, timeZone: timeZone))"
        }
        if let proof = agent.proof, proof.stopped { return "proved \(ago(proof.at, now: now))" }
        if let last = agent.lastCall { return "last call \(ago(last, now: now))" }
        return "not proved yet"
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<60: return "just now"
        case ..<3600: return "\(seconds / 60)m ago"
        case ..<86_400: return "\(seconds / 3600)h ago"
        default: return "\(seconds / 86_400)d ago"
        }
    }

    static func tallySpans(_ tally: HooksFacts.Tally) -> [Screen.Span] {
        guard tally != HooksFacts.Tally() else { return [] }
        var spans = [Screen.Span("today ", .detail), Screen.Span("\(tally.ran) ran")]
        if tally.stopped > 0 { spans += [Screen.Span(" · "), Screen.Span("\(tally.stopped) stopped", .bad)] }
        if tally.wouldStop > 0 { spans += [Screen.Span(" · "), Screen.Span("\(tally.wouldStop) would stop", .warn)] }
        return spans
    }

    static func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(1, width - text.count))
    }

    // MARK: --json

    struct Document: Encodable, Equatable {
        struct Row: Encodable, Equatable {
            let agent: String
            /// What is set: `on`, `watch` or `off`.
            let mode: String
            /// What is true now.
            let state: HookState
            var step: String?
            var provedAt: String?
            var lastCall: String?
            var until: String?
            let ranToday: Int
            let stoppedToday: Int
            let wouldStopToday: Int
        }

        let schema = "rv.hooks.v1"
        /// `on`, or `watch` while every agent is watched.
        let all: String
        let teamPin: Bool
        let agents: [Row]
        let boxes: [String: Int]
        /// The command to run next, and whether only the owner can.
        let next: String?
        let needsPerson: Bool

        enum CodingKeys: String, CodingKey {
            case schema, all, agents, boxes, next
            case teamPin = "team_pin"
            case needsPerson = "needs_person"
        }
    }

    static func document(_ facts: HooksFacts, only: HookHost? = nil) -> Document {
        let shown = facts.agents.filter { only == nil || $0.host == only }.sorted { $0.host.rawValue < $1.host.rawValue }
        let states = shown.map { facts.state($0) }
        return Document(
            all: (facts.observesAll || facts.pause != nil) && facts.teamPin == false ? HookSetting.watch.rawValue : HookSetting.on.rawValue,
            teamPin: facts.teamPin,
            agents: shown.map { agent in
                let state = facts.state(agent)
                return Document.Row(
                    agent: agent.host.rawValue, mode: HookSetting(agent.mode).rawValue, state: state,
                    step: state == .needsYou ? step(agent.host) : nil,
                    provedAt: agent.proof.flatMap { $0.stopped ? ClockText.iso($0.at) : nil },
                    lastCall: agent.lastCall.map(ClockText.iso),
                    until: (facts.watchEnds(agent) ?? (facts.watches(agent) ? nil : agent.agentBlock?.until)).map(ClockText.iso),
                    ranToday: agent.today.ran, stoppedToday: agent.today.stopped, wouldStopToday: agent.today.wouldStop)
            },
            boxes: facts.boxes,
            next: states.contains(where: \.isFixable) ? "\(command) fix" : nil,
            needsPerson: states.contains { $0 == .needsYou || $0 == .taken })
    }
}

/// The three words a person sets: `rv hooks codex on|watch|off`.
enum HookSetting: String, CaseIterable, Equatable {
    case on
    case watch
    case off

    init(_ mode: HostMode) {
        switch mode {
        case .block: self = .on
        case .observe: self = .watch
        case .off: self = .off
        }
    }

    var mode: HostMode {
        switch self {
        case .on: .block
        case .watch: .observe
        case .off: .off
        }
    }
}
