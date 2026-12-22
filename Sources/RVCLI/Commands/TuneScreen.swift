import Foundation
import RVDomain

/// The words of `rv tune`: the v3 Everyday Magic "Tune" frame. Pure.
///
/// The frame's last line ("false alarms 41 → 9") needs a retrained judge
/// to score the week again; rv has no such number, so the closing line
/// says what was saved instead.
struct TuneScreen: Equatable {
    private typealias Glyph = CommandVocabulary.Glyph

    /// Longest command a card shows before the ellipsis.
    static let commandWidth = 44

    var calls: [TuneCall]
    var keepsLog: Bool

    var heading: String {
        let rv = Glyph.rv.rawValue
        guard calls.isEmpty == false else {
            if keepsLog == false {
                return "\n  \(rv) This Mac keeps no decision log, so rv has no commands to ask about.\n"
            }
            return "\n  \(rv) No judge calls to ask about this week.\n"
                + "    rv asks only about commands the judge worried about that you have not answered.\n"
        }
        let count = calls.count == 1 ? "1 call" : "\(calls.count) calls"
        return "\n  \(rv) \(count) from this week. Was rv right to worry?\n\n"
    }

    /// `  1/5  rm -rf ./dist        risk 0.81  `, the answer typed after it.
    func card(_ index: Int) -> String {
        let call = calls[index]
        let shown = Self.clipped(DisplayedText.field(call.command), to: column)
        let pad = String(repeating: " ", count: max(0, column - shown.count))
        return "  \(index + 1)/\(calls.count)  \(shown)\(pad)        \(Self.risk(call.risk))  "
    }

    /// Shown after an answer rv did not understand, before the card again.
    static let hint = "       y: rv was right to worry · n: a false alarm · Enter skips · q stops\n"

    func closing(_ outcome: TuneSession.Outcome, file: URL, home: HomePath?) -> String {
        var lines = [""]
        if outcome.saved > 0 {
            let answers = outcome.saved == 1 ? "1 answer" : "\(outcome.saved) answers"
            lines.append("  \(Glyph.done.rawValue) Thanks. Saved \(answers) on this Mac for the judge's next retrain.")
        } else if outcome.failed == false {
            lines.append("  Nothing saved.")
        }
        if outcome.failed {
            lines.append("  \(Glyph.stopped.rawValue) rv could not save that answer to \(Self.shown(file, home: home)).")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static let needsTerminal = """
        \(Glyph.stopped.rawValue) rv tune asks you at a terminal: your answers teach rv's judge, so an agent can't give them.
        \(Glyph.next.rawValue) \(CommandVocabulary.Command.tune.invocation) --json   this week's calls, read-only

        """

    static func labelsUnreadable(_ file: URL, home: HomePath?) -> String {
        "\(Glyph.stopped.rawValue) rv will not read \(shown(file, home: home)): it must be a regular file only you can read and write.\n"
    }

    /// `risk 0.74`; `risk    —` when no judge-log row has the score.
    static func risk(_ risk: Double?) -> String {
        guard let risk else { return "risk    —" }
        return "risk " + String(format: "%.2f", risk)
    }

    private var column: Int {
        min(Self.commandWidth, calls.map { DisplayedText.field($0.command).count }.max() ?? 0)
    }

    static func clipped(_ text: String, to width: Int) -> String {
        guard text.count > width, width > 1 else { return text }
        return String(text.prefix(width - 1)) + "…"
    }

    /// `~/.config/rv/tune/labels.jsonl` for a file under home.
    static func shown(_ file: URL, home: HomePath?) -> String {
        let path = file.path
        guard let home else { return path }
        let root = home.rawValue.hasSuffix("/") ? String(home.rawValue.dropLast()) : home.rawValue
        guard root.count > 1, path.hasPrefix(root + "/") else { return path }
        return "~" + path.dropFirst(root.count)
    }
}

/// `rv tune --json`: the calls `rv tune` would ask about, read-only.
struct TuneRobot: Encodable, Equatable {
    let schema = "rv.tune.v1"
    let windowDays = 7
    var calls: [Call]
    /// Answers already saved (`~/.config/rv/tune/labels.jsonl`).
    var answered: Int
    /// False when this Mac keeps no decision log.
    var decisionLog: Bool

    init(calls: [TuneCall], answered: Int, keepsLog: Bool) {
        self.calls = calls.map(Call.init)
        self.answered = answered
        self.decisionLog = keepsLog
    }

    struct Call: Encodable, Equatable {
        var command: String
        var host: String
        /// `block` (would stop) or `review` (would ask a person).
        var judge: TuneWorry
        var risk: Double?
        var seen: Int
        var stopped: Bool
        var unlocked: Bool
        var lastSeen: Date

        init(_ call: TuneCall) {
            command = call.command
            host = call.host
            judge = call.worry
            risk = call.risk
            seen = call.seen
            stopped = call.stopped
            unlocked = call.unlocked
            lastSeen = call.lastSeen
        }

        enum CodingKeys: String, CodingKey {
            case command, host, judge, risk, seen, stopped, unlocked
            case lastSeen = "last_seen"
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(command, forKey: .command)
            try container.encode(host, forKey: .host)
            try container.encode(judge, forKey: .judge)
            try container.encode(risk, forKey: .risk)
            try container.encode(seen, forKey: .seen)
            try container.encode(stopped, forKey: .stopped)
            try container.encode(unlocked, forKey: .unlocked)
            try container.encode(lastSeen, forKey: .lastSeen)
        }
    }

    enum CodingKeys: String, CodingKey {
        case schema, calls, answered
        case windowDays = "window_days"
        case decisionLog = "decision_log"
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schema, forKey: .schema)
        try container.encode(windowDays, forKey: .windowDays)
        try container.encode(calls, forKey: .calls)
        try container.encode(answered, forKey: .answered)
        try container.encode(decisionLog, forKey: .decisionLog)
    }
}
