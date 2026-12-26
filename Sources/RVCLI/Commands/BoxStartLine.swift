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
    /// Keys rv keeps that this project gets as stand-ins (``BoxProjectKeys``).
    var projectKeys = 0
    /// Services whose key the project lists and rv does not keep (`Resend`).
    var missingKeys: [String] = []
    /// When the front door started, for the timing.
    var started: ContinuousClock.Instant = ContinuousClock.now
    /// The boxed project as shown (`~/code/app`), for the step header.
    var folder: String? = nil
    /// The names of the logins rv holds for the agent (`OPENAI_API_KEY`).
    var loginNames: [String] = []
    /// Agents already in this box: `with claude, same files` (no git) or
    /// `with claude · own branch rv/codex-1`.
    var sharing: String? = nil
    /// Add-ons attached to the box (`swift 6.4`, ``BoxAddons/readyWord(_:)``).
    var addons: [String] = []
    /// What the box starts without, named under Ready.
    var leftOut: [BoxLeftOut] = []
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
            text = ink.rv(summary.agent) + ink.detail(" · " + detail) + (ink.timingIfWorthIt(elapsed).map { " " + $0 } ?? "") + "\n"
        }
        if let next { text += "  " + ink.hint(next) + "\n" }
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
        ink.header(summary.agent, note: summary.folder.map { DisplayedText.field($0) })
    }

    /// `Box       `: a step's name, padded so the details line up.
    private static func label(_ name: String) -> String {
        name.count < 10 ? name + String(repeating: " ", count: 10 - name.count) : name + " "
    }

    // MARK: v2 (mockup 2mRemSYPnLNsKg8ezDsR95)

    /// `Resend missing`, `Resend, Exa and 2 more missing`; nil when none is.
    static func missingWords(_ summary: BoxStartSummary) -> String? {
        let names = summary.missingKeys.map { DisplayedText.field($0) }
        guard names.isEmpty == false else { return nil }
        let more = names.count > 2 ? " and \(names.count - 2) more" : ""
        return names.prefix(2).joined(separator: ", ") + more + " missing"
    }

    /// The keys the box got as stand-ins: `4 ready · Resend missing` with
    /// the keys rv keeps, else `OPENAI_API_KEY as a stand-in · the real one
    /// stays here`, or `none needed`.
    static func keysDetail(_ summary: BoxStartSummary, keys: Int, short: Bool = false) -> String {
        if summary.projectKeys > 0 || summary.missingKeys.isEmpty == false {
            return ([keys > 0 ? "\(keys) ready" : nil, missingWords(summary)].compactMap(\.self)).joined(separator: " · ")
        }
        let names = summary.loginNames.map { DisplayedText.field($0) }
        let masked = max(0, keys - names.count)
        if short {
            let count = max(keys, names.count)
            return count == 0 ? "none needed" : count == 1 ? "1 key as a stand-in" : "\(count) keys as stand-ins"
        }
        let parts = names + (masked > 0 ? [masked == 1 ? "1 project key" : "\(masked) project keys"] : [])
        guard parts.isEmpty == false else { return "none needed" }
        let one = parts.count == 1 && masked <= 1
        return parts.joined(separator: ", ")
            + (one ? " as a stand-in · the real one stays here" : " as stand-ins · the real ones stay here")
    }

    /// More servers than this are counted, not named.
    static let namedServers = 4

    /// `wax, gh · through rv`, or `16 servers`; nil when the box reaches none.
    static func serversDetail(_ summary: BoxStartSummary, wall: BoxWall) -> String? {
        let servers = (wall == .linux ? summary.servers : []).map { DisplayedText.field($0) } + (summary.github ? ["gh"] : [])
        guard servers.count <= namedServers else { return "\(servers.count) servers" }
        return servers.isEmpty ? nil : servers.joined(separator: ", ") + " · through rv"
    }

    /// `micro-VM · 2 CPUs · 2 GB`. The box helper's own defaults stand in
    /// when the launch names none.
    static func boxDetail(wall: BoxWall, cpus: Int?, memoryMiB: Int?) -> String {
        guard wall == .linux else { return wallWord(wall) }
        let cpus = cpus ?? 2
        let gigabytes = Double(memoryMiB ?? 2048) / 1024
        let memory = gigabytes.rounded() == gigabytes ? "\(Int(gigabytes)) GB" : String(format: "%.1f GB", gigabytes)
        return "micro-VM · \(cpus) CPU\(cpus == 1 ? "" : "s") · \(memory)"
    }

    /// What every start ends with (`\r\n` between lines, raw mode may be on):
    ///
    ///     ✓ Ready     micro-VM · rv-qa-box · browser · 1 key · wax    14m 31s
    ///       Ctrl-] d steps away · rv undo rewinds a turn
    ///       rv browser shows its screen
    ///
    /// `folder` names the boxed folder (a start that showed its steps);
    /// `next` is one more step when the box still needs one. What the box
    /// starts without comes last (``BoxLeftOut``).
    /// `with claude, same files`, or `with claude · own branch rv/codex-1`.
    static func sharing(others: [String], branch: String?) -> String? {
        guard others.isEmpty == false else { return nil }
        let names = others.map(DisplayedText.field).joined(separator: ", ")
        guard let branch else { return "with \(names), same files" }
        return "with \(names) · own branch \(DisplayedText.field(branch))"
    }

    static func ready(
        _ summary: BoxStartSummary, wall: BoxWall, keys: Int, seconds: Double, folder: Bool, next: String?,
        columns: Int, ink: Ink
    ) -> String {
        var parts = [wallWord(wall)]
        if let sharing = summary.sharing { parts.append(DisplayedText.field(sharing)) }
        if folder, let shown = summary.folder ?? summary.place {
            parts.append(DisplayedText.field(PathText.lastComponent(shown)))
        }
        parts += summary.addons
        if keys > 0 { parts.append(keys == 1 ? "1 key" : "\(keys) keys") }
        let servers = (wall == .linux ? summary.servers : []).map { DisplayedText.field($0) } + (summary.github ? ["gh"] : [])
        if servers.isEmpty == false {
            parts.append(servers.count > namedServers ? "\(servers.count) servers" : servers.joined(separator: ", "))
        }
        var lines = [InkLanded("Ready", parts.joined(separator: " · "), seconds: seconds).text(columns: columns, ink: ink)]
        let away = wall == .linux ? "Ctrl-] d steps away · " : ""
        lines.append("  " + ink.detail(away + "rv undo rewinds a turn"))
        if summary.addons.contains(BoxBrowser.addonName) {
            lines.append("  " + ink.detail("\(CommandVocabulary.Command.browser.invocation) shows its screen"))
        }
        if let next { lines.append("  \(ink.hintMark) \(next)") }
        lines += BoxLeftOut.lines(summary.leftOut, columns: columns, ink: ink)
        return lines.joined(separator: "\r\n") + "\r\n"
    }
}
