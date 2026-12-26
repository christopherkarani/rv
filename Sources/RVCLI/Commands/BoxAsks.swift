import Foundation
import RVDomain
import RVIPC
import RVTheme

/// Where a box's owner answers it: at the terminal on Linux, in rv's own
/// approval window on a Mac.
enum BoxAnswers {
    static let here = BoxHelp.isLinux

    /// Why `rv box asks` and its answers do nothing on this computer.
    static var refusal: BoxRefusal? {
        switch BoxHost.here {
        case .linux: here ? nil : BoxPlan.linuxHostRefusal
        case .mac:
            BoxRefusal(why: "On a Mac a box asks in rv's own window, so there is nothing to answer here.", fix: "rv box list")
        }
    }
}

/// `rv box approve` and `rv box decline`: the owner's answer to one ask.
struct BoxAnswerRequest: Equatable, Sendable {
    var decision: DecideBoxAskParams.Decision
    /// The first characters of the ask's id; nil takes the only one waiting.
    var ask: String?

    static let words: Set = ["--help", "-h"]

    static func command(_ decision: DecideBoxAskParams.Decision) -> String { "rv box \(decision.rawValue)" }

    static func parse(_ decision: DecideBoxAskParams.Decision, _ rest: [String]) -> Result<BoxTarget, BoxRefusal> {
        let command = command(decision)
        let ids = rest.filter { words.contains($0) == false }
        if let stray = ids.first(where: { $0.hasPrefix("-") }) {
            return .failure(BoxRefusal(
                why: "\(command) has no \(DisplayedText.field(stray)) option.", fix: BoxAsks.command, exitCode: 64))
        }
        guard ids.count < 2 else {
            return .failure(BoxRefusal(why: "\(command) answers one at a time.", fix: BoxAsks.command, exitCode: 64))
        }
        if let id = ids.first, BoxAsks.isID(id) == false {
            return .failure(BoxRefusal(
                why: "\(DisplayedText.field(id)) is not the id of anything a box asks for.", fix: BoxAsks.command,
                exitCode: 64))
        }
        return .success(.answer(BoxAnswerRequest(decision: decision, ask: ids.first)))
    }
}

/// What boxes ask their owner for, in words. Pure; `BoxAsksRun` reads rvd.
///
/// Everything but rv's own words came out of a box: each value is escaped
/// for an approval, and one that is too long to read says how much is left.
enum BoxAsks {
    static let command = "rv box asks"
    static let idLength = 6
    static let longest = 400

    /// An ask, and the project its box is for (nil when that can't be told).
    struct Row: Equatable, Sendable {
        var ask: BoxAsk
        var project: String?
    }

    // MARK: Which one

    static func id(_ ask: BoxAsk) -> String { String(ask.id.uuidString.lowercased().prefix(idLength)) }

    static func isID(_ word: String) -> Bool {
        (4 ... 36).contains(word.count) && word.allSatisfy { ($0.isASCII && $0.isHexDigit) || $0 == "-" }
    }

    enum Choice: Equatable {
        case one(Row)
        case none
        case several
        case unknown(String)
    }

    static func choose(_ wanted: String?, from rows: [Row]) -> Choice {
        guard let wanted else {
            guard let first = rows.first else { return .none }
            return rows.count == 1 ? .one(first) : .several
        }
        let hits = rows.filter { $0.ask.id.uuidString.lowercased().hasPrefix(wanted.lowercased()) }
        guard let first = hits.first else { return .unknown(wanted) }
        return hits.count == 1 ? .one(first) : .several
    }

    // MARK: Words

    /// What it comes to: `push to main in acme/api`, or the request itself
    /// when the owner's own `approve` rule holds it.
    static func title(_ ask: BoxAsk) -> String { ask.summary.map(shown) ?? request(ask) }

    static func request(_ ask: BoxAsk) -> String { "\(shown(ask.method)) \(shown(ask.host + ask.path))" }

    /// The lines under the title.
    static func facts(_ row: Row, home: String?, now: Date) -> [String] {
        let ask = row.ask
        var lines: [String] = []
        var facts: [String] = []
        if ask.isUpload == false {
            if ask.summary != nil { lines.append(request(ask)) }
            lines += ask.headers.map { "\(shown($0.name)): \(shown($0.value))" }
            facts.append("with \(shown(ask.secret))")
        }
        if ask.isUpload == false, ask.bodyBytes > 0 { facts.append("sends \(ask.bodyBytes.formatted(.number.locale(Locale(identifier: "en_US")))) bytes") }
        facts.append("box for " + (row.project.map { shown(BoxPlan.displayPath($0, home: home)) } ?? "a project rv can't name"))
        facts.append(left(ask, now: now))
        return lines + [facts.joined(separator: " · ")]
    }

    static func left(_ ask: BoxAsk, now: Date) -> String {
        let seconds = Double(ask.expiresAtMs) / 1_000 - now.timeIntervalSince1970
        return seconds < 60 ? "under a minute left" : "\(Int(seconds / 60)) min left"
    }

    static func text(_ rows: [Row], home: String?, now: Date, ink: Ink = Ink(colorOffPalette)) -> String {
        guard let first = rows.first else {
            return ink.header("box asks", right: "nothing waits for you") + "\n"
        }
        var lines = [ink.header("box asks", right: rows.count == 1 ? "1 waits for you" : "\(rows.count) wait for you"), ""]
        let indent = String(repeating: " ", count: idLength + 4)
        for row in rows {
            lines.append("  \(ink.name(id(row.ask)))  \(title(row.ask))")
            lines += facts(row, home: home, now: now).map { indent + ink.detail($0) }
        }
        lines += ["", ink.hint("Say yes to one:", command: "\(BoxAnswerRequest.command(.approve)) \(id(first.ask))")]
        return lines.joined(separator: "\n") + "\n"
    }

    /// What the owner reads just before the password.
    static func question(_ row: Row, _ decision: DecideBoxAskParams.Decision, home: String?, now: Date) -> String {
        let head = switch decision {
        case .approve: row.ask.isUpload ? "Say yes to this?" : "Let this through once?"
        case .decline: "Say no to this?"
        }
        return (["\(CommandVocabulary.Glyph.rv.rawValue) rv  \(head)", "  \(title(row.ask))"]
            + facts(row, home: home, now: now).map { "  " + $0 } + ["  fingerprint \(fingerprint(row.ask))"])
            .joined(separator: "\n") + "\n"
    }

    static func fingerprint(_ ask: BoxAsk) -> String { String(ask.digest.prefix(12)) }

    static func answered(_ ask: BoxAsk, _ decision: DecideBoxAskParams.Decision) -> String {
        let done = CommandVocabulary.Glyph.done.rawValue
        return switch decision {
        case .approve:
            "\(done) Approved\(ask.isUpload ? ". The box may keep sending there" : ", once: \(title(ask))")\n"
                + "  If the agent already stopped waiting, tell it to run the same command again within a minute.\n"
        case .decline:
            ask.isUpload
                ? "\(done) Declined. The box can send nothing more there.\n"
                : "\(done) Declined: \(title(ask))\n  Nothing was sent.\n"
        }
    }

    private static func shown(_ text: String) -> String {
        let left = text.count - longest
        return DisplayedText.approvalText(String(text.prefix(longest))) + (left > 0 ? "… (\(left) more characters)" : "")
    }

    // MARK: JSON

    /// `rv box asks --json`.
    struct Document: Encodable, Equatable {
        struct Entry: Encodable, Equatable {
            var id: String
            var summary: String?
            var method: String
            var host: String
            var path: String
            var secret: String
            var bytes: Int
            var headers: [BoxAsk.Header]
            var project: String?
            var fingerprint: String
            var expiresAt: Date
        }

        let schema = "rv.box.asks.v1"
        var asks: [Entry]

        init(_ rows: [Row]) {
            asks = rows.map { row in
                Entry(
                    id: BoxAsks.id(row.ask), summary: row.ask.summary, method: row.ask.method, host: row.ask.host,
                    path: row.ask.path, secret: row.ask.secret, bytes: row.ask.bodyBytes, headers: row.ask.headers,
                    project: row.project, fingerprint: BoxAsks.fingerprint(row.ask),
                    expiresAt: Date(timeIntervalSince1970: Double(row.ask.expiresAtMs) / 1_000))
            }
        }
    }
}
