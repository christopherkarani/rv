import Foundation
import RVDomain
import RVIsolation
import RVTheme

/// What `rv claude`, `rv codex` and `rv agy` say once the box is up: one
/// line, then nothing unless something needs you.
///
///     ◆ rv claude · boxed · micro-VM · wax, gh, 2 keys ready · 0.8 s
///
/// Started in a folder below the project, it names the folder it boxed:
///
///     ◆ rv claude · ~/mono · boxed · micro-VM · ready · 0.8 s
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
}

enum BoxStartLine {
    private typealias Glyph = CommandVocabulary.Glyph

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

    /// `0.8 s` under ten seconds, `14 s` above, `2m 05s` past a minute.
    static func seconds(_ value: Double) -> String {
        let value = max(0, value)
        if value < 10 { return String(format: "%.1f s", value) }
        let whole = Int(value.rounded())
        if whole < 60 { return "\(whole) s" }
        return "\(whole / 60)m \(String(format: "%02d", whole % 60))s"
    }

    /// The line, then the one step when the box has no keys staged and, on
    /// a first start in the micro-VM, how to step away.
    static func text(
        _ summary: BoxStartSummary, wall: BoxWall, keys: Int, seconds elapsed: Double, firstStart: Bool,
        next: String?, palette: Palette
    ) -> String {
        let servers = wall == .linux ? summary.servers : []
        let detail = [
            "boxed", wallWord(wall), readiness(servers: servers, github: summary.github, keys: keys), seconds(elapsed),
        ].joined(separator: " · ")
        let place = summary.place.map { DisplayedText.field($0) + " · " } ?? ""
        var text = "\(palette.heading)\(Glyph.rv.rawValue)\(palette.reset) rv \(summary.agent) · \(place)" + dim(detail, palette)
            + "\n"
        if firstStart, wall == .linux {
            text += "  " + dim("Ctrl-] d steps away and leaves it running", palette) + "\n"
        }
        // Said once, on the first start: what rv undo can't take back.
        if firstStart { text += "  " + dim(HelpCatalog.undoLimit, palette) + "\n" }
        if let next { text += "  \(palette.trace)\(Glyph.next.rawValue)\(palette.reset) \(next)\n" }
        return text
    }

    private static func dim(_ text: String, _ palette: Palette) -> String {
        palette.colorsEnabled ? "\(palette.muted)\(text)\(palette.reset)" : text
    }
}
