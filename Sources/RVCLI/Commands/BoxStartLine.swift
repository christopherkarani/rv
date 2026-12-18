import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// What `rv claude`, `rv codex` and `rv agy` say once the box is up, in
/// rv ink. Every start after the first is one line, details grey and the
/// time in brackets:
///
///     ◆ rv claude · boxed · micro-VM · wax, gh, 2 keys ready [0.8s]
///
/// Started in a folder below the project, it names the folder it boxed:
///
///     ◆ rv claude · ~/mono · boxed · micro-VM · ready [0.8s]
///
/// A project's first start, or a start slower than ``slowStart``, shows
/// what rv did as `✓` steps instead, only the steps that happened:
///
///     ◆ rv claude ~/code/app
///     ✓ Box       micro-VM [0.6s]
///     ✓ Keys      OPENAI_API_KEY, 2 project keys as stand-ins
///     ✓ MCP       wax, gh through rv
///       Ready. Ctrl-] d steps away · rv undo rewinds a turn
///
/// `--verbose` keeps the header and the `✓ Box ready` step instead. Pure;
/// the front door gathers the facts, `BoxRun` prints once the host launched.
struct BoxStartSummary: Equatable, Sendable {
    var agent: String
    /// The boxed project as shown (`~/mono`), when it is not the folder
    /// the command started in; nil when it is.
    var place: String? = nil
    /// Mac-only MCP servers the box reaches through rv (`BoxMCPBridge`).
    var servers: [String] = []
    /// gh and git in the box work through rv (the GitHub login is wired).
    var github = false
    /// Logins rv holds for the agent, as stand-ins in the box.
    var logins = 0
    /// Keys in the project's own files (`.env`...) the box gets as
    /// placeholders; nil while still being counted.
    var maskedKeys: BoxKeyCount?
    /// When the front door started, for the timing.
    var started: ContinuousClock.Instant = ContinuousClock.now
    /// The boxed project as shown (`~/code/app`), for the step header.
    var folder: String? = nil
    /// The names of the logins rv holds for the agent (`OPENAI_API_KEY`).
    var loginNames: [String] = []
}

enum BoxStartLine {
    private typealias Glyph = CommandVocabulary.Glyph

    /// A start slower than this shows its steps, as a first start does.
    static let slowStart = 2.0

    /// The wall as the line names it.
    static func wallWord(_ wall: BoxWall) -> String {
        switch wall {
        case .linux: "micro-VM"
        case .cage: "Mac cage"
        case .mac: "macOS VM"
        }
    }

    /// `wax, gh, 2 keys ready`, or `ready` when the box got none of them.
    static func readiness(servers: [String], github: Bool, keys: Int) -> String {
        var parts = servers.map { DisplayedText.field($0) }
        if github { parts.append("gh") }
        if keys > 0 { parts.append(keys == 1 ? "1 key" : "\(keys) keys") }
        return parts.isEmpty ? "ready" : parts.joined(separator: ", ") + " ready"
    }

    /// Whether this start shows its steps rather than the one line.
    static func showsSteps(firstStart: Bool, seconds: Double) -> Bool {
        firstStart || seconds > slowStart
    }

    /// The line (or the steps), then the one step when the box has no
    /// keys staged.
    static func text(
        _ summary: BoxStartSummary, wall: BoxWall, keys: Int, seconds elapsed: Double, firstStart: Bool,
        next: String?, palette: Palette, headerShown: Bool = false
    ) -> String {
        let ink = Ink(palette)
        var text: String
        if showsSteps(firstStart: firstStart, seconds: elapsed) || headerShown {
            text = steps(
                summary, wall: wall, keys: keys, seconds: elapsed, firstStart: firstStart, ink: ink,
                headerShown: headerShown)
        } else {
            let servers = wall == .linux ? summary.servers : []
            let place = summary.place.map { DisplayedText.field($0) + " · " } ?? ""
            let detail = place + ["boxed", wallWord(wall), readiness(servers: servers, github: summary.github, keys: keys)]
                .joined(separator: " · ")
            text = ink.rv(summary.agent) + ink.detail(" · " + detail) + " " + ink.detail(Ink.timing(elapsed)) + "\n"
        }
        if let next { text += "  \(palette.trace)\(Glyph.next.rawValue)\(palette.reset) \(next)\n" }
        return text
    }

    /// The `✓` steps: the box with the real total time, then the keys and
    /// MCP servers the box got, each only when it got some, then how to
    /// step away and, on a first start, what rv undo can't take back.
    static func steps(
        _ summary: BoxStartSummary, wall: BoxWall, keys: Int, seconds elapsed: Double, firstStart: Bool, ink: Ink,
        headerShown: Bool = false
    ) -> String {
        var lines = headerShown ? [] : [header(summary, ink: ink)]
        lines.append(ink.doneLine(label("Box") + ink.detail(wallWord(wall)), seconds: elapsed))
        let names = summary.loginNames.map { DisplayedText.field($0) }
        let masked = max(0, keys - names.count)
        let keyParts = names + (masked > 0 ? [masked == 1 ? "1 project key" : "\(masked) project keys"] : [])
        if keyParts.isEmpty == false {
            lines.append("\(ink.done) " + label("Keys") + ink.detail(keyParts.joined(separator: ", ") + " as stand-ins"))
        }
        let servers = (wall == .linux ? summary.servers : []).map { DisplayedText.field($0) } + (summary.github ? ["gh"] : [])
        if servers.isEmpty == false {
            lines.append("\(ink.done) " + label("MCP") + ink.detail(servers.joined(separator: ", ") + " through rv"))
        }
        let away = wall == .linux ? "Ctrl-] d steps away · " : ""
        lines.append("  Ready. " + ink.detail(away + "rv undo rewinds a turn"))
        // Said once, on the first start: what rv undo can't take back.
        if firstStart { lines.append("  " + ink.detail(HelpCatalog.undoLimit)) }
        return lines.joined(separator: "\n") + "\n"
    }

    /// `◆ rv claude ~/code/app`: the steps' header. Said before the image
    /// download's ✓ when there is one, so the steps stay under it.
    static func header(_ summary: BoxStartSummary, ink: Ink) -> String {
        let folder = summary.folder.map { " " + ink.detail(DisplayedText.field($0)) } ?? ""
        return ink.rv(summary.agent) + folder
    }

    /// `Box       `: a step's name, padded so the details line up.
    private static func label(_ name: String) -> String {
        name.count < 10 ? name + String(repeating: " ", count: 10 - name.count) : name + " "
    }
}
