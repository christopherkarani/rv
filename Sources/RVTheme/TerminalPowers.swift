/// What the terminal can do beyond colour (the bold look, 2026-12-20):
/// clickable links, a progress bar in the tab and Dock, a tab title, and a
/// desktop notification. Detection only reads variables, so it is safe over
/// SSH and in tmux; anything not detected stays off and the words print as
/// plain text. A pipe, CI or an agent turns every power off.
public struct TerminalPowers: Equatable, Sendable {
    /// OSC 8 hyperlinks.
    public var links: Bool
    /// OSC 9;4 progress (the tab's bar, and the Dock in Ghostty and iTerm2).
    public var progress: Bool
    /// OSC 0/2 tab title.
    public var title: Bool
    /// OSC 9 (iTerm2, Ghostty, WezTerm) or OSC 777 (Ghostty, kitty) notification.
    public var notify: Notify

    public enum Notify: Equatable, Sendable {
        case none
        case osc9
        case osc777
    }

    public init(links: Bool = false, progress: Bool = false, title: Bool = false, notify: Notify = .none) {
        self.links = links
        self.progress = progress
        self.title = title
        self.notify = notify
    }

    public static let none = TerminalPowers()

    /// `RV_TERMINAL_POWERS=0` turns them all off.
    public static let environmentKey = "RV_TERMINAL_POWERS"

    /// The powers of the terminal behind this environment. `isTerminal`
    /// is stdout's; `quiet` is true under an agent, in CI or with motion
    /// off, where nothing but words should reach the screen.
    public init(environment: [String: String], isTerminal: Bool, quiet: Bool) {
        guard isTerminal, quiet == false,
              (environment[Self.environmentKey] ?? "1") != "0",
              (environment["TERM"] ?? "").lowercased() != "dumb"
        else {
            self = .none
            return
        }
        // tmux and screen swallow OSC unless passthrough is set up; keep off.
        if environment["TMUX"] != nil || (environment["TERM"] ?? "").hasPrefix("screen") {
            self = .none
            return
        }
        let program = environment["TERM_PROGRAM"] ?? ""
        let term = (environment["TERM"] ?? "").lowercased()
        switch program {
        case "ghostty":
            self.init(links: true, progress: true, title: true, notify: .osc777)
        case "iTerm.app":
            let version = environment["TERM_PROGRAM_VERSION"] ?? ""
            self.init(links: true, progress: Self.atLeast(version, 3, 6), title: true, notify: .osc9)
        case "WezTerm":
            self.init(links: true, progress: true, title: true, notify: .osc9)
        case "vscode":
            self.init(links: true, progress: false, title: false, notify: .none)
        default:
            if term.contains("kitty") {
                self.init(links: true, progress: false, title: true, notify: .osc777)
            } else if environment["WT_SESSION"] != nil {
                self.init(links: true, progress: true, title: true, notify: .none)
            } else {
                // Terminal.app and unknown terminals: titles are safe everywhere.
                self.init(links: false, progress: false, title: program == "Apple_Terminal", notify: .none)
            }
        }
    }

    static func atLeast(_ version: String, _ major: Int, _ minor: Int) -> Bool {
        let parts = version.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        guard let first = parts.first else { return false }
        let second = parts.count > 1 ? parts[1] : 0
        return first > major || (first == major && second >= minor)
    }

    // MARK: Sequences (empty when the power is off)

    /// OSC 9;4: `fraction` nil clears the bar; 0...1 sets it.
    public func progressSequence(_ fraction: Double?) -> String {
        guard progress else { return "" }
        guard let fraction else { return "\u{1B}]9;4;0;0\u{07}" }
        let percent = Int((min(1, max(0, fraction)) * 100).rounded())
        return "\u{1B}]9;4;1;\(percent)\u{07}"
    }

    /// OSC 9;4 error state (red bar) for a step that failed.
    public func progressFailed() -> String {
        progress ? "\u{1B}]9;4;2;100\u{07}" : ""
    }

    public func titleSequence(_ text: String) -> String {
        title ? "\u{1B}]2;\(Self.clean(text))\u{07}" : ""
    }

    public func notifySequence(title: String, body: String) -> String {
        switch notify {
        case .none: return ""
        case .osc9: return "\u{1B}]9;\(Self.clean(title)): \(Self.clean(body))\u{07}"
        case .osc777: return "\u{1B}]777;notify;\(Self.clean(title));\(Self.clean(body))\u{07}"
        }
    }

    /// Control characters and `;` never reach an OSC payload.
    static func clean(_ text: String) -> String {
        String(text.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != ";" }.map(Character.init))
    }
}
